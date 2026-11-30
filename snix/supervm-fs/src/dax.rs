//! Materialization cache backing virtio-fs DAX mappings.
//!
//! Regular files in a castore are blobs, and [snix_castore::fs::SnixStoreFs]
//! serves their contents lazily: `read` streams bytes out of a [BlobReader],
//! which may be assembled from chunks and may be backed by remote storage.
//!
//! DAX cannot be served that way. Setting up a mapping means handing the VMM a
//! file descriptor to `mmap` into its DAX window, so the content has to exist
//! as a real file on the host with a stable offset. This module provides that
//! backing by materializing blobs into a directory, one file per blob, named by
//! the blob's digest.
//!
//! Entries are content-addressed, which is what makes the cache useful beyond a
//! single guest: when several virtio-fs frontends share one cache directory, a
//! blob mapped by more than one guest resolves to the same host file, and hence
//! to the same host page cache pages. Sharing is a property of the addressing
//! scheme rather than of any deduplication pass.
//!
//! Entries are immutable once published. They live in a ring of generation
//! directories, `gen-<n>`. A new entry joins the newest generation, and so does
//! an old entry when a mapping request finds it in the older half of the ring.
//! When the newest generation has used its share of the byte cap the ring
//! advances, and the oldest generation loses its names. Recency therefore costs
//! one hard link per entry per trip round the ring, and no bookkeeping on a hit
//! in the newer half.
//!
//! A file in use is never forgotten. Opening an entry takes a shared lock on
//! it, and the lock belongs to the descriptor sent to the VMM, so it lasts as
//! long as any mapping made from that descriptor. A file still locked when its
//! generation retires keeps a name in `.locks/mapped`, where a later request for
//! the same blob finds it, and guests go on sharing one copy. Those names are
//! outside the cap. Each goes once its file is unlocked, which is checked when
//! a generation retires and when a worker starts.

use std::{
    collections::HashSet,
    fs,
    io::{self, Read},
    num::NonZeroU64,
    os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};

use data_encoding::HEXLOWER;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tracing::{debug, instrument, warn};

use snix_castore::{B3Digest, blob_engine::BlobEngine, fs::dax::DaxBacking};

/// Generations in the ring. Each may publish an equal share of the byte cap.
const GENERATIONS: u64 = 4;

/// Concurrent fetches across all processes; one digest always uses one stripe.
const STRIPES: u8 = 16;

/// Files that left the ring while a guest mapped them, by the same names.
const MAPPED: &str = ".locks/mapped";

/// A stripe is held while its blob is fetched, so a waiter outlasts one fetch.
const MATERIALIZE_DEADLINE: Duration = Duration::from_secs(60);
const STRIPE_WAIT: Duration = Duration::from_secs(75);

/// The budget lock covers a few directory operations and, when a generation
/// retires, one look at each of its files. It never covers a fetch.
const BUDGET_WAIT: Duration = Duration::from_secs(10);

/// A directory of blob contents materialized as files, keyed by blob digest.
///
/// Cloning is cheap; clones share the underlying cache. Multiple processes may
/// share one directory concurrently.
#[derive(Clone)]
pub struct DaxCache {
    handle: Arc<CacheHandle>,
    blob_limit: Option<NonZeroU64>,
    cache_limit: Option<NonZeroU64>,
}

struct CacheHandle {
    dir: PathBuf,
    _worker_lease: fs::File,
    sync_writes: bool,
}

/// Published files counted by offline maintenance, not allocated disk blocks.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct CachePruneStats {
    pub entries: u64,
    pub logical_bytes: u64,
    pub staging_entries: u64,
    pub staging_logical_bytes: u64,
}

impl DaxCache {
    /// Resolve a cache domain beneath a trusted, operator-owned cache root.
    pub fn domain_dir(root: &Path, domain: &str) -> io::Result<PathBuf> {
        if domain.is_empty()
            || domain.len() > 64
            || !domain
                .bytes()
                .all(|c| matches!(c, b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_'))
        {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid DAX cache domain",
            ));
        }
        let dir = root.join(format!("domain-{domain}"));
        match fs::symlink_metadata(&dir) {
            Ok(metadata) if !metadata.is_dir() => Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "DAX cache domain is not a real directory",
            )),
            Ok(_) => Ok(dir),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(dir),
            Err(err) => Err(err),
        }
    }

    /// Opens a cache at an operator-provided path.
    pub fn new(dir: impl Into<PathBuf>) -> io::Result<Self> {
        Self::open(dir.into(), true)
    }

    /// Opens a shared per-user tmpfs cache unless an operator supplies a root.
    pub fn for_worker(root: Option<PathBuf>, domain: Option<&str>) -> io::Result<Self> {
        if let Some(root) = root {
            let dir = match domain {
                Some(domain) => Self::domain_dir(&root, domain)?,
                None => root,
            };
            return Self::new(dir);
        }

        let root = runtime_cache_root()?;
        let dir = Self::domain_dir(&root, domain.unwrap_or("default"))?;
        Self::open(dir, false)
    }

    fn open(dir: PathBuf, sync_writes: bool) -> io::Result<Self> {
        fs::create_dir_all(dir.join(".locks"))?;

        let worker_lease = lifecycle_lock(&dir, false)?;
        // A writer may have died while retiring a generation, and guests may
        // have stopped mapping files since anything last looked.
        if let Err(error) = release_unused(&dir) {
            warn!(%error, "failed to release unused DAX cache files");
        }
        Ok(Self {
            handle: Arc::new(CacheHandle {
                dir,
                _worker_lease: worker_lease,
                sync_writes,
            }),
            blob_limit: None,
            cache_limit: None,
        })
    }

    /// Set a per-worker admission cap without affecting the shared cache lock.
    pub fn with_blob_limit(mut self, limit: NonZeroU64) -> Self {
        self.blob_limit = Some(limit);
        self
    }

    pub fn admits_blob_size(&self, size: u64) -> bool {
        self.blob_limit.is_none_or(|limit| size <= limit.get())
    }

    /// Cap the logical bytes that lookups can find. Reaching the cap evicts the
    /// oldest generation; it never refuses a request. All writers to this
    /// directory must use the same cap.
    pub fn with_cache_limit(mut self, limit: NonZeroU64) -> Self {
        self.cache_limit = Some(limit);
        self
    }

    fn generation_dir(&self, generation: u64) -> PathBuf {
        generation_dir(self.dir(), generation)
    }

    /// Opens `name` in the newest generation that has it, or else among the
    /// files that left the ring while mapped. A hit there or in the older half
    /// of the ring is linked into the newest generation, so entries in demand
    /// outlive the generation they were first published in.
    fn find(&self, name: &str, size: u64) -> io::Result<Option<fs::File>> {
        let mut places: Vec<(PathBuf, bool)> = list_generations(self.dir())?
            .into_iter()
            .enumerate()
            .map(|(age, generation)| {
                let is_old = age as u64 >= GENERATIONS / 2;
                (self.generation_dir(generation).join(name), is_old)
            })
            .collect();
        places.push((self.dir().join(MAPPED).join(name), true));
        for (path, is_old) in places {
            match Self::open_entry(&path) {
                Ok(file) => {
                    if is_old
                        && let Err(error) = self.publish(&path, name, size)
                        // Losing the name to a concurrent rotation is not an
                        // error: the open file is still the entry.
                        && error.kind() != io::ErrorKind::NotFound
                    {
                        warn!(%error, "failed to refresh a DAX cache entry");
                    }
                    return Ok(Some(file));
                }
                // The name may also have gone since its directory was listed.
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error),
            }
        }
        Ok(None)
    }

    /// Published bytes per live generation, oldest first. The record lives in
    /// the budget lock file, which the caller holds. It is recounted when it
    /// does not describe the directories present, as after a crash between two
    /// steps of a rotation or after offline maintenance.
    fn read_ledger(&self, lock: &fs::File) -> io::Result<Vec<(u64, u64)>> {
        let mut live = list_generations(self.dir())?;
        live.reverse();
        let mut record = Vec::new();
        lock.take(4096).read_to_end(&mut record)?;
        let recorded: Option<Vec<(u64, u64)>> =
            std::str::from_utf8(&record).ok().and_then(|text| {
                text.lines()
                    .map(|line| {
                        let (generation, used) = line.split_once(' ')?;
                        Some((generation.parse().ok()?, used.parse().ok()?))
                    })
                    .collect()
            });
        if let Some(recorded) = recorded
            && recorded
                .iter()
                .map(|&(generation, _)| generation)
                .eq(live.iter().copied())
        {
            return Ok(recorded);
        }
        live.into_iter()
            .map(|generation| {
                Ok((
                    generation,
                    published_bytes(&self.generation_dir(generation))?,
                ))
            })
            .collect()
    }

    /// Give `source` the name `name` in the newest generation, advancing the
    /// ring and retiring old generations as the cap requires.
    ///
    /// This never refuses for space. The cap decides what is forgotten, not
    /// what is served: a guest that cannot map a file has no other way to read
    /// it once it has negotiated DAX for that inode.
    fn publish(&self, source: &Path, name: &str, size: u64) -> io::Result<()> {
        let limit = self.cache_limit.map_or(u64::MAX, NonZeroU64::get);
        let share = (limit / GENERATIONS).max(1);
        let lock = open_cache_lock(&self.dir().join(".locks/budget"))?;
        lock_within(&lock, BUDGET_WAIT)?;
        let mut ledger = self.read_ledger(&lock)?;

        if ledger
            .last()
            .is_none_or(|&(_, used)| used > 0 && used.saturating_add(size) > share)
        {
            let next = ledger.last().map_or(0, |&(newest, _)| newest + 1);
            fs::create_dir(self.generation_dir(next))?;
            ledger.push((next, 0));
        }
        // Link before retiring: `source` may be in the generation about to go.
        let (newest, used) = ledger.last_mut().expect("a newest generation exists");
        match fs::hard_link(source, self.generation_dir(*newest).join(name)) {
            Ok(()) => {
                *used = used.saturating_add(size);
                if size > limit {
                    warn!(
                        blob.size = size,
                        limit, "a single blob exceeds the DAX cache cap"
                    );
                }
            }
            // Another writer published this digest first; its inode stands.
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
            Err(error) => return Err(error),
        }

        // Beyond the ring's length, also retire whatever a blob larger than a
        // share needs, so that the cap holds unless one blob alone exceeds it.
        let mut retired = false;
        while ledger.len() > 1
            && (ledger.len() as u64 > GENERATIONS
                || ledger
                    .iter()
                    .fold(0u64, |sum, &(_, used)| sum.saturating_add(used))
                    > limit)
        {
            let (oldest, _) = ledger.remove(0);
            // One rename takes every name in the generation out of reach.
            fs::rename(
                self.generation_dir(oldest),
                self.dir().join(format!(".locks/retired-{oldest}")),
            )?;
            retired = true;
        }

        let record: String = ledger
            .iter()
            .map(|(generation, used)| format!("{generation} {used}\n"))
            .collect();
        lock.set_len(0)?;
        lock.write_all_at(record.as_bytes(), 0)?;
        if retired && let Err(error) = release_unused_locked(self.dir()) {
            warn!(%error, "failed to release unused DAX cache files");
        }
        Ok(())
    }

    /// Scan or remove published files and abandoned staging while excluding workers.
    /// The caller must stop all VMMs using the cache before deleting files:
    /// the VMM may retain mappings after its worker exits. Deletion is not
    /// transactional; if an I/O error occurs, retry against the remaining files.
    pub fn prune_offline(dir: &Path, delete: bool) -> io::Result<CachePruneStats> {
        let _maintenance = lifecycle_lock(dir, true)?;
        let mut stats = CachePruneStats::default();

        let mut generations: Vec<PathBuf> = list_generations(dir)?
            .into_iter()
            .map(|generation| generation_dir(dir, generation))
            .collect();
        generations.extend(retired_generations(dir)?);
        if dir.join(MAPPED).is_dir() {
            generations.push(dir.join(MAPPED));
        }
        // An entry carried round the ring has one name per generation it visited.
        let mut counted = HashSet::new();
        for generation in generations {
            for (path, metadata) in entries(&generation)? {
                if delete {
                    fs::remove_file(path)?;
                }
                if counted.insert((metadata.dev(), metadata.ino())) {
                    stats.entries += 1;
                    stats.logical_bytes = stats.logical_bytes.saturating_add(metadata.len());
                }
            }
            if delete {
                // Only an empty directory goes; anything unrelated stays put.
                let _ = fs::remove_dir(&generation);
            }
        }
        if delete {
            // Whatever generations remain are recounted by the next writer.
            open_cache_lock(&dir.join(".locks/budget"))?.set_len(0)?;
        }
        // A crash can leave a staging file even if its stripe is never used again.
        // Enumerate exact staging names; never unlink stripe locks or lifecycle.
        for stripe in 0..STRIPES {
            let path = staging_path(&stripe_lock_path(dir, stripe));
            let metadata = match fs::symlink_metadata(&path) {
                Ok(metadata) if metadata.is_file() => metadata,
                Ok(_) => continue,
                Err(err) if err.kind() == io::ErrorKind::NotFound => continue,
                Err(err) => return Err(err),
            };
            if delete {
                fs::remove_file(path)?;
            }
            stats.staging_entries += 1;
            stats.staging_logical_bytes =
                stats.staging_logical_bytes.saturating_add(metadata.len());
        }
        Ok(stats)
    }

    /// The directory backing this cache.
    pub fn dir(&self) -> &Path {
        self.handle.dir.as_path()
    }

    /// Opens a cache file and marks it as in use, for as long as this
    /// descriptor, a copy of it, or a mapping made from either exists.
    fn open_entry(path: &Path) -> io::Result<fs::File> {
        let file = open_unlocked(path)?;
        file.lock_shared()?;
        // The last name can go between the two steps above. Whoever removed it
        // found the file unused, and nothing can share it from here on.
        if file.metadata()?.nlink() == 0 {
            return Err(io::ErrorKind::NotFound.into());
        }
        Ok(file)
    }

    /// Returns an open file holding the contents of `digest`, materializing it
    /// from `blob_engine` if it is not present yet. `expected_size` is the
    /// castore file size; staging never writes beyond it.
    ///
    /// Safe to call concurrently for the same digest, both across threads and
    /// across processes sharing the directory.
    #[instrument(skip_all, fields(blob.digest = %digest), err)]
    pub fn open_blob<BE>(
        &self,
        digest: &B3Digest,
        expected_size: u64,
        blob_engine: &BE,
        tokio_handle: &tokio::runtime::Handle,
    ) -> io::Result<Arc<fs::File>>
    where
        BE: BlobEngine + ?Sized,
    {
        if !self.admits_blob_size(expected_size) {
            return Err(io::Error::new(
                io::ErrorKind::FileTooLarge,
                "blob exceeds DAX admission limit",
            ));
        }
        // Digests are hex-encoded rather than rendered with [B3Digest]'s
        // [std::fmt::Display], which uses standard base64 and can contain `/`.
        let name = HEXLOWER.encode(digest.as_ref());

        // Another process (or a previous run) may already have published this
        // entry, so look before doing any work.
        let file = match self.find(&name, expected_size)? {
            Some(file) => file,
            None => {
                let stripe_path = stripe_lock_path(self.dir(), digest.as_ref()[0] % STRIPES);
                let lock = open_cache_lock(&stripe_path)?;
                lock_within(&lock, STRIPE_WAIT)?;
                // A rotation under way may be about to name this blob among the
                // mapped files.
                if !retired_generations(self.dir())?.is_empty()
                    && let Err(error) = release_unused(self.dir())
                {
                    warn!(%error, "failed to release unused DAX cache files");
                }
                match self.find(&name, expected_size)? {
                    Some(file) => file,
                    None => {
                        let temp = staging_path(&stripe_path);
                        self.stage(
                            digest,
                            expected_size,
                            &temp,
                            blob_engine,
                            tokio_handle,
                            MATERIALIZE_DEADLINE,
                        )?;
                        // Open the staged inode before naming it. The name can
                        // be retired at any moment; this descriptor cannot.
                        let staged = Self::open_entry(&temp);
                        if staged.is_ok()
                            && let Err(error) = self.publish(&temp, &name, expected_size)
                        {
                            // Verified, so still served; only sharing is lost.
                            warn!(%error, "serving a DAX blob that could not be published");
                        }
                        self.remove_temp(&temp);
                        debug!(blob.size = expected_size, "materialized blob for DAX");
                        staged?
                    }
                }
            }
        };

        let metadata = file.metadata()?;
        if !metadata.is_file() || metadata.len() != expected_size {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "invalid DAX cache entry",
            ));
        }

        Ok(Arc::new(file))
    }

    /// Writes the verified contents of `digest` to the staging file `temp`.
    ///
    /// Staging keeps the fetch outside the budget lock and lets a reader see
    /// either no entry or a complete one. On failure nothing is left behind.
    fn stage<BE>(
        &self,
        digest: &B3Digest,
        expected_size: u64,
        temp: &Path,
        blob_engine: &BE,
        tokio_handle: &tokio::runtime::Handle,
        deadline: Duration,
    ) -> io::Result<()>
    where
        BE: BlobEngine + ?Sized,
    {
        // The stripe lock outlives this call, so any existing staging file
        // on this stripe belongs to an interrupted materialization.
        match fs::remove_file(temp) {
            Ok(()) => {}
            Err(err) if err.kind() == io::ErrorKind::NotFound => {}
            Err(err) => return Err(err),
        }
        let out = fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o400)
            .open(temp)?;

        let result = tokio_handle.block_on(async {
            tokio::time::timeout(deadline, async {
                let mut reader = blob_engine
                    .open_read(digest, Some(expected_size))
                    .await
                    .map_err(io::Error::other)?
                    .ok_or_else(|| {
                        io::Error::new(io::ErrorKind::NotFound, "blob not found in blob engine")
                    })?;

                let mut out = tokio::fs::File::from_std(out);
                let mut size = 0u64;
                let mut hasher = blake3::Hasher::new();
                let mut buffer = vec![0; 64 * 1024];
                loop {
                    let count = reader.read(&mut buffer).await?;
                    if count == 0 {
                        break;
                    }
                    size = size.checked_add(count as u64).ok_or_else(|| {
                        io::Error::new(io::ErrorKind::InvalidData, "DAX blob size overflow")
                    })?;
                    if size > expected_size {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "DAX blob exceeds declared size",
                        ));
                    }
                    hasher.update(&buffer[..count]);
                    out.write_all(&buffer[..count]).await?;
                }
                if size != expected_size {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "DAX blob size mismatch",
                    ));
                }
                if B3Digest::from(hasher.finalize()) != *digest {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "DAX blob digest mismatch",
                    ));
                }

                if self.handle.sync_writes {
                    out.sync_all().await?;
                } else {
                    // Finish Tokio's queued writes before publishing the tmpfs file.
                    out.flush().await?;
                }
                Ok(())
            })
            .await
            .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "DAX materialization timed out"))?
        });
        if result.is_err() {
            self.remove_temp(temp);
        }
        result
    }

    /// Best-effort removal for an inert staging file.
    fn remove_temp(&self, temp: &Path) {
        if let Err(e) = fs::remove_file(temp)
            && e.kind() != io::ErrorKind::NotFound
        {
            warn!(%e, "failed to remove temporary DAX cache file");
        }
    }
}

fn is_digest_filename(name: &std::ffi::OsStr) -> bool {
    let name = name.as_encoded_bytes();
    name.len() == 64 && name.iter().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
}

fn generation_dir(dir: &Path, generation: u64) -> PathBuf {
    dir.join(format!("gen-{generation}"))
}

fn stripe_lock_path(dir: &Path, stripe: u8) -> PathBuf {
    dir.join(".locks").join(format!("{stripe:x}"))
}

fn staging_path(stripe_lock: &Path) -> PathBuf {
    stripe_lock.with_extension("tmp")
}

/// The number in a name this module wrote, such as `gen-12`.
fn numbered(name: &std::ffi::OsStr, prefix: &str) -> Option<u64> {
    let digits = name.to_str()?.strip_prefix(prefix)?;
    let number: u64 = digits.parse().ok()?;
    // `parse` also accepts a sign and leading zeros, which would alias.
    (number.to_string() == digits).then_some(number)
}

/// Live generations, newest first.
fn list_generations(dir: &Path) -> io::Result<Vec<u64>> {
    let mut generations = Vec::new();
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        if let Some(generation) = numbered(&entry.file_name(), "gen-")
            && entry.file_type()?.is_dir()
        {
            generations.push(generation);
        }
    }
    generations.sort_unstable_by(|a, b| b.cmp(a));
    Ok(generations)
}

/// The regular files in `generation` named like cache entries.
fn entries(generation: &Path) -> io::Result<Vec<(PathBuf, fs::Metadata)>> {
    let mut entries = Vec::new();
    for entry in fs::read_dir(generation)? {
        let entry = entry?;
        if is_digest_filename(&entry.file_name()) {
            let metadata = fs::symlink_metadata(entry.path())?;
            if metadata.is_file() {
                entries.push((entry.path(), metadata));
            }
        }
    }
    Ok(entries)
}

fn published_bytes(generation: &Path) -> io::Result<u64> {
    Ok(entries(generation)?.iter().fold(0, |bytes, (_, metadata)| {
        bytes.saturating_add(metadata.len())
    }))
}

/// Generations that a writer has taken out of the ring and not yet deleted.
fn retired_generations(dir: &Path) -> io::Result<Vec<PathBuf>> {
    let mut retired = Vec::new();
    for entry in fs::read_dir(dir.join(".locks"))? {
        let entry = entry?;
        if numbered(&entry.file_name(), "retired-").is_some() && entry.file_type()?.is_dir() {
            retired.push(entry.path());
        }
    }
    Ok(retired)
}

fn open_unlocked(path: &Path) -> io::Result<fs::File> {
    fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
}

/// Removes the name `path` unless its file is in use, and reports whether it
/// did. The file stays locked until the name has gone, so that a request which
/// opened it meanwhile sees the removal.
fn remove_if_unused(path: &Path) -> io::Result<bool> {
    let file = open_unlocked(path)?;
    match file.try_lock() {
        Ok(()) => fs::remove_file(path).map(|()| true),
        Err(fs::TryLockError::WouldBlock) => Ok(false),
        Err(fs::TryLockError::Error(error)) => Err(error),
    }
}

/// Deletes retired generations, keeping a name in [MAPPED] for each of their
/// files that is in use, and drops the names there whose files no longer are.
///
/// The caller holds the budget lock. Two processes looking at one file at the
/// same moment would each take the other for a guest.
fn release_unused_locked(dir: &Path) -> io::Result<()> {
    let mapped = dir.join(MAPPED);
    for retired in retired_generations(dir)? {
        for (path, _) in entries(&retired)? {
            if remove_if_unused(&path)? {
                continue;
            }
            fs::create_dir_all(&mapped)?;
            match fs::hard_link(&path, mapped.join(path.file_name().expect("an entry name"))) {
                Ok(()) => {}
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
                Err(error) => return Err(error),
            }
        }
        fs::remove_dir_all(retired)?;
    }
    match entries(&mapped) {
        Ok(entries) => entries
            .iter()
            .try_for_each(|(path, _)| remove_if_unused(path).map(drop)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn release_unused(dir: &Path) -> io::Result<()> {
    let lock = open_cache_lock(&dir.join(".locks/budget"))?;
    lock_within(&lock, BUDGET_WAIT)?;
    release_unused_locked(dir)
}

fn open_cache_lock(path: &Path) -> io::Result<fs::File> {
    let file = fs::OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "DAX cache lock is not a regular file",
        ));
    }
    Ok(file)
}

fn lifecycle_lock(dir: &Path, exclusive: bool) -> io::Result<fs::File> {
    let file = open_cache_lock(&dir.join(".locks/lifecycle"))?;
    match if exclusive {
        file.try_lock()
    } else {
        file.try_lock_shared()
    } {
        Ok(()) => Ok(file),
        Err(fs::TryLockError::Error(err)) => Err(err),
        Err(fs::TryLockError::WouldBlock) => Err(io::Error::new(
            io::ErrorKind::WouldBlock,
            "DAX cache is in use by a worker or maintenance process",
        )),
    }
}

fn lock_within(lock: &fs::File, wait: Duration) -> io::Result<()> {
    let deadline = Instant::now() + wait;
    loop {
        match lock.try_lock() {
            Ok(()) => return Ok(()),
            Err(fs::TryLockError::Error(err)) => return Err(err),
            Err(fs::TryLockError::WouldBlock) => {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    return Err(io::Error::new(
                        io::ErrorKind::WouldBlock,
                        "DAX cache lock busy",
                    ));
                }
                std::thread::sleep(remaining.min(Duration::from_millis(10)));
            }
        }
    }
}

fn runtime_cache_root() -> io::Result<PathBuf> {
    use std::os::unix::fs::DirBuilderExt;

    // SAFETY: geteuid takes no arguments and always returns the effective UID.
    let uid = unsafe { libc::geteuid() };
    let root = PathBuf::from(format!("/dev/shm/supervm-{uid}"));
    match fs::DirBuilder::new().mode(0o700).create(&root) {
        Ok(()) => {}
        Err(err) if err.kind() == io::ErrorKind::AlreadyExists => {}
        Err(err) => return Err(err),
    }
    let meta = fs::symlink_metadata(&root)?;
    if !meta.is_dir() || meta.uid() != uid || meta.mode() & 0o077 != 0 {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!(
                "DAX runtime cache directory is not private: {}",
                root.display()
            ),
        ));
    }
    Ok(root)
}

#[cfg(test)]
pub(crate) fn test_cache_dir() -> tempfile::TempDir {
    #[cfg(target_os = "linux")]
    return tempfile::tempdir_in("/dev/shm").unwrap();
    #[cfg(not(target_os = "linux"))]
    return tempfile::tempdir().unwrap();
}

impl<BE: BlobEngine + ?Sized> DaxBacking<BE> for DaxCache {
    fn admits_blob_size(&self, size: u64) -> bool {
        DaxCache::admits_blob_size(self, size)
    }

    fn open_blob(
        &self,
        digest: &B3Digest,
        size: u64,
        engine: &BE,
        runtime: &tokio::runtime::Handle,
    ) -> io::Result<Arc<fs::File>> {
        DaxCache::open_blob(self, digest, size, engine, runtime)
    }
}

impl std::fmt::Debug for DaxCache {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DaxCache")
            .field("dir", &self.dir())
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use snix_castore::{
        fixtures::{HELLOWORLD_BLOB_CONTENTS, HELLOWORLD_BLOB_DIGEST},
        utils::gen_test_blob_engine,
    };

    #[test]
    fn cache_entry_does_not_follow_symlinks() {
        let dir = test_cache_dir();
        let target = dir.path().join("target");
        let entry = dir.path().join("entry");
        std::fs::write(&target, b"not cache data").unwrap();
        std::os::unix::fs::symlink(target, &entry).unwrap();
        assert_eq!(
            DaxCache::open_entry(&entry).unwrap_err().raw_os_error(),
            Some(libc::ELOOP)
        );
    }

    /// Every name a lookup can reach, with the generation holding it.
    fn published(dir: &Path) -> Vec<(u64, String)> {
        let mut found = Vec::new();
        for generation in list_generations(dir).unwrap() {
            for entry in std::fs::read_dir(generation_dir(dir, generation)).unwrap() {
                let name = entry.unwrap().file_name().into_string().unwrap();
                found.push((generation, name));
            }
        }
        found.sort();
        found
    }

    fn name(digest: &B3Digest) -> String {
        HEXLOWER.encode(digest.as_ref())
    }

    fn staging_of(dir: &Path, digest: &B3Digest) -> PathBuf {
        staging_path(&stripe_lock_path(dir, digest.as_ref()[0] % STRIPES))
    }

    /// Distinct four-byte blobs, so that a cap can be counted in entries.
    async fn four_byte_blobs(count: u8) -> (Arc<dyn BlobEngine>, Vec<B3Digest>) {
        let engine = Arc::new(gen_test_blob_engine()) as Arc<dyn BlobEngine>;
        let mut digests = Vec::new();
        for fill in 0..count {
            let contents = [fill; 4];
            let mut writer = engine.open_write().await;
            tokio::io::copy(&mut &contents[..], &mut writer)
                .await
                .unwrap();
            writer.close().await.unwrap();
            drop(writer);
            digests.push(B3Digest::from(blake3::hash(&contents)));
        }
        (engine, digests)
    }

    #[tokio::test]
    async fn a_full_cache_forgets_its_oldest_generation_instead_of_refusing() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        // Four generations with a share of four bytes each hold one blob apiece.
        let cache = DaxCache::new(&root)
            .unwrap()
            .with_cache_limit(16u64.try_into().unwrap());
        let (engine, digests) = four_byte_blobs(5).await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let open = |digest: &B3Digest| {
                cache
                    .open_blob(digest, 4, engine.as_ref(), &handle)
                    .unwrap()
            };
            let ring = |generations: std::ops::Range<u64>| -> Vec<_> {
                generations
                    .map(|n| (n, name(&digests[n as usize])))
                    .collect()
            };
            for digest in &digests[..4] {
                open(digest);
            }
            assert_eq!(published(&root), ring(0..4));

            open(&digests[4]);
            assert_eq!(published(&root), ring(1..5));
            assert!(!root.join(".locks/retired-0").exists());
            assert!(!root.join(MAPPED).exists());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_mapped_file_outlives_its_generation_until_it_is_unmapped() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        let cache = DaxCache::new(&root)
            .unwrap()
            .with_cache_limit(16u64.try_into().unwrap());
        let (engine, digests) = four_byte_blobs(6).await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let open = |index: usize| {
                cache
                    .open_blob(&digests[index], 4, engine.as_ref(), &handle)
                    .unwrap()
            };
            let inode = |file: &std::fs::File| file.metadata().unwrap().ino();
            let mapped = |index: usize| root.join(MAPPED).join(name(&digests[index]));
            // A descriptor held open stands for a VMM's mapping.
            let held = open(0);
            (1..5).for_each(|index| drop(open(index)));
            assert_eq!(
                published(&root),
                (1..5)
                    .map(|index| (index as u64, name(&digests[index])))
                    .collect::<Vec<_>>()
            );
            assert!(mapped(0).exists() && !mapped(1).exists());

            // A second request shares the file and brings it back into the ring.
            assert_eq!(inode(&open(0)), inode(&held));
            assert!(published(&root).contains(&(5, name(&digests[0]))));

            // Once nothing maps the file, its name outside the ring goes with
            // the next generation to retire.
            drop(held);
            open(5);
            assert!(!mapped(0).exists());
        })
        .await
        .unwrap();
    }

    /// The kernel behaviour that lets the cache see a VMM's mappings.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_mapping_keeps_its_file_in_use_after_the_descriptor_closes() {
        use std::os::fd::AsRawFd;

        let dir = test_cache_dir();
        let path = dir.path().join("ab".repeat(32));
        std::fs::write(&path, b"data").unwrap();
        let file = DaxCache::open_entry(&path).unwrap();
        // SAFETY: maps four bytes of a file this test owns, read-only.
        let mapping = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                4,
                libc::PROT_READ,
                libc::MAP_SHARED,
                file.as_raw_fd(),
                0,
            )
        };
        assert_ne!(mapping, libc::MAP_FAILED);
        drop(file);
        assert!(!remove_if_unused(&path).unwrap());
        // SAFETY: unmaps exactly the mapping made above.
        assert_eq!(unsafe { libc::munmap(mapping, 4) }, 0);
        assert!(remove_if_unused(&path).unwrap());
    }

    #[test]
    fn a_new_worker_finishes_an_interrupted_rotation() {
        let dir = test_cache_dir();
        let retired = dir.path().join(".locks/retired-0");
        std::fs::create_dir_all(&retired).unwrap();
        let (used, unused) = ("ab".repeat(32), "cd".repeat(32));
        std::fs::write(retired.join(&used), b"data").unwrap();
        std::fs::write(retired.join(&unused), b"data").unwrap();
        let held = DaxCache::open_entry(&retired.join(&used)).unwrap();

        DaxCache::new(dir.path()).unwrap();
        assert!(!retired.exists());
        let mapped = dir.path().join(MAPPED);
        assert!(mapped.join(&used).exists() && !mapped.join(&unused).exists());

        drop(held);
        DaxCache::new(dir.path()).unwrap();
        assert!(!mapped.join(&used).exists());
    }

    #[tokio::test]
    async fn an_entry_still_in_use_is_carried_round_the_ring() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        let cache = DaxCache::new(&root)
            .unwrap()
            .with_cache_limit(16u64.try_into().unwrap());
        let (engine, digests) = four_byte_blobs(5).await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let open = |index: usize| {
                cache
                    .open_blob(&digests[index], 4, engine.as_ref(), &handle)
                    .unwrap()
            };
            let inode = |file: &std::fs::File| file.metadata().unwrap().ino();
            let kept = open(0);
            open(1);
            open(2);
            // Now two generations old, the first entry is linked into a new one
            // by this hit, while its neighbour is left to age out.
            assert_eq!(inode(&open(0)), inode(&kept));
            open(3);
            open(4);
            assert_eq!(
                published(&root),
                [(2, 2), (3, 0), (4, 3), (5, 4)]
                    .map(|(generation, index)| (generation, name(&digests[index])))
            );
            assert_eq!(inode(&open(0)), inode(&kept));
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_hit_in_the_generation_about_to_retire_keeps_the_entry() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        let cache = DaxCache::new(&root)
            .unwrap()
            .with_cache_limit(16u64.try_into().unwrap());
        let (engine, digests) = four_byte_blobs(4).await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let open = |index: usize| {
                cache
                    .open_blob(&digests[index], 4, engine.as_ref(), &handle)
                    .unwrap()
            };
            let kept = open(0);
            (1..4).for_each(|index| drop(open(index)));
            // The ring is full: this hit retires the generation it is found in.
            let again = open(0);
            assert_eq!(
                again.metadata().unwrap().ino(),
                kept.metadata().unwrap().ino()
            );
            assert_eq!(
                published(&root),
                [(1, 1), (2, 2), (3, 3), (4, 0)]
                    .map(|(generation, index)| (generation, name(&digests[index])))
            );
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn a_blob_that_cannot_be_published_is_still_served() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        // A directory cannot be opened as the budget lock.
        std::fs::create_dir_all(root.join(".locks/budget")).unwrap();
        let cache = DaxCache::new(&root).unwrap();
        let engine = blob_engine_with_helloworld().await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let size = HELLOWORLD_BLOB_CONTENTS.len() as u64;
            let file = cache
                .open_blob(&HELLOWORLD_BLOB_DIGEST, size, engine.as_ref(), &handle)
                .unwrap();
            assert_eq!(read_all(&file), HELLOWORLD_BLOB_CONTENTS);
            assert!(published(&root).is_empty());
            assert!(!staging_of(&root, &HELLOWORLD_BLOB_DIGEST).exists());
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn the_cap_holds_for_blobs_larger_than_a_share_and_survives_a_lost_ledger() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        // A share of one byte: every blob is oversized, and two exceed the cap.
        let cache = DaxCache::new(&root)
            .unwrap()
            .with_cache_limit(6u64.try_into().unwrap());
        let (engine, digests) = four_byte_blobs(2).await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            cache
                .open_blob(&digests[0], 4, engine.as_ref(), &handle)
                .unwrap();
            // Without its record, the next writer counts what is published.
            std::fs::write(root.join(".locks/budget"), b"").unwrap();
            std::fs::write(root.join("gen-0/unrelated"), b"not a cache entry").unwrap();
            cache
                .open_blob(&digests[1], 4, engine.as_ref(), &handle)
                .unwrap();
            assert_eq!(published(&root), [(1, name(&digests[1]))]);
            assert_eq!(
                std::fs::read_to_string(root.join(".locks/budget")).unwrap(),
                "1 4\n"
            );
        })
        .await
        .unwrap();
    }

    #[tokio::test]
    async fn blob_budget_rejects_before_materialization_and_allows_exact_size() {
        let dir = test_cache_dir();
        let root = dir.path().to_path_buf();
        let size = HELLOWORLD_BLOB_CONTENTS.len() as u64;
        let cache = DaxCache::new(&root)
            .unwrap()
            .with_blob_limit(size.try_into().unwrap());
        let engine = blob_engine_with_helloworld().await;
        let handle = tokio::runtime::Handle::current();
        tokio::task::spawn_blocking(move || {
            let digest = &HELLOWORLD_BLOB_DIGEST;
            let error = cache
                .open_blob(digest, size + 1, engine.as_ref(), &handle)
                .unwrap_err();
            assert_eq!(error.kind(), std::io::ErrorKind::FileTooLarge);
            assert!(published(&root).is_empty());
            assert!(
                cache
                    .open_blob(digest, size, engine.as_ref(), &handle)
                    .is_ok()
            );
        })
        .await
        .unwrap();
    }

    #[test]
    fn domain_cache_paths_cannot_traverse_or_alias() {
        let root = test_cache_dir();
        let a = DaxCache::domain_dir(root.path(), "a").unwrap();
        let b = DaxCache::domain_dir(root.path(), "b").unwrap();
        assert_ne!(a, b);
        let _worker = DaxCache::new(&a).unwrap();
        let worker = DaxCache::new(&b).unwrap();
        drop(worker);
        assert!(DaxCache::prune_offline(&a, false).is_err());
        assert!(DaxCache::prune_offline(&b, false).is_ok());
        for invalid in ["", ".", "..", "a/b", "A"] {
            assert!(DaxCache::domain_dir(root.path(), invalid).is_err());
        }
        std::os::unix::fs::symlink(a, root.path().join("domain-alias")).unwrap();
        assert!(DaxCache::domain_dir(root.path(), "alias").is_err());
    }

    #[test]
    fn cache_locks_do_not_follow_symlinks_or_accept_directories() {
        let dir = test_cache_dir();
        let target = dir.path().join("target");
        let link = dir.path().join("lock");
        std::fs::write(&target, b"keep").unwrap();
        std::os::unix::fs::symlink(&target, &link).unwrap();
        assert_eq!(
            open_cache_lock(&link).unwrap_err().raw_os_error(),
            Some(libc::ELOOP)
        );
        assert!(open_cache_lock(dir.path()).is_err());
        assert_eq!(std::fs::read(target).unwrap(), b"keep");
    }

    #[test]
    fn offline_prune_excludes_workers_and_preserves_unrelated_files() {
        let dir = test_cache_dir();
        let cache = DaxCache::new(dir.path()).unwrap();
        let peer = DaxCache::new(dir.path()).unwrap();
        let clone = cache.clone();
        drop((cache, peer));
        assert_eq!(
            DaxCache::prune_offline(dir.path(), true)
                .unwrap_err()
                .kind(),
            std::io::ErrorKind::WouldBlock
        );
        drop(clone);
        let maintenance = lifecycle_lock(dir.path(), true).unwrap();
        assert_eq!(
            DaxCache::new(dir.path()).unwrap_err().kind(),
            std::io::ErrorKind::WouldBlock
        );
        drop(maintenance);

        let generation = dir.path().join("gen-0");
        std::fs::create_dir(&generation).unwrap();
        let entry = generation.join("ab".repeat(32));
        let unrelated = generation.join("keep");
        let symlink = generation.join("cd".repeat(32));
        let directory = generation.join("ef".repeat(32));
        std::fs::write(&entry, b"data").unwrap();
        std::fs::write(&unrelated, b"keep").unwrap();
        std::os::unix::fs::symlink(&unrelated, &symlink).unwrap();
        std::fs::create_dir(&directory).unwrap();
        // A generation retired by a writer that died before deleting it. It
        // holds a second name for the entry above and one entry of its own.
        let retired = dir.path().join(".locks/retired-3");
        std::fs::create_dir(&retired).unwrap();
        std::fs::hard_link(&entry, retired.join("ab".repeat(32))).unwrap();
        std::fs::write(retired.join("01".repeat(32)), b"more").unwrap();
        let mapped = dir.path().join(MAPPED);
        std::fs::create_dir(&mapped).unwrap();
        std::fs::write(mapped.join("02".repeat(32)), b"held").unwrap();
        let staging = dir.path().join(".locks/0.tmp");
        std::fs::hard_link(&entry, &staging).unwrap();
        let stripe_lock = dir.path().join(".locks/0");
        std::fs::write(&stripe_lock, b"").unwrap();
        std::fs::write(dir.path().join(".locks/budget"), b"0 4\n").unwrap();
        let expected = CachePruneStats {
            entries: 3,
            logical_bytes: 12,
            staging_entries: 1,
            staging_logical_bytes: 4,
        };
        assert_eq!(
            DaxCache::prune_offline(dir.path(), false).unwrap(),
            expected
        );
        assert!(entry.exists() && retired.exists());
        assert_eq!(DaxCache::prune_offline(dir.path(), true).unwrap(), expected);
        assert!(!entry.exists() && !staging.exists() && !retired.exists() && !mapped.exists());
        assert!(stripe_lock.exists());
        assert!(unrelated.is_file() && symlink.is_symlink() && directory.is_dir());
        assert_eq!(
            std::fs::read(dir.path().join(".locks/budget")).unwrap(),
            b""
        );
        assert!(DaxCache::new(dir.path()).is_ok());
    }

    async fn blob_engine_with_helloworld() -> Arc<dyn BlobEngine> {
        let blob_engine = Arc::new(gen_test_blob_engine()) as Arc<dyn BlobEngine>;
        let mut w = blob_engine.open_write().await;
        let mut contents = HELLOWORLD_BLOB_CONTENTS;
        tokio::io::copy(&mut contents, &mut w).await.unwrap();
        w.close().await.unwrap();
        drop(w);
        blob_engine
    }

    fn read_all(file: &std::fs::File) -> Vec<u8> {
        let mut buf = Vec::new();
        file.try_clone().unwrap().read_to_end(&mut buf).unwrap();
        buf
    }

    #[tokio::test]
    async fn materializes_blob_contents() {
        let dir = test_cache_dir();
        let blob_engine = blob_engine_with_helloworld().await;
        let cache = DaxCache::new(dir.path()).unwrap();
        let staging = staging_of(dir.path(), &HELLOWORLD_BLOB_DIGEST);
        std::fs::write(&staging, "partial contents from a crashed process").unwrap();

        let file = tokio::task::spawn_blocking({
            let cache = cache.clone();
            let blob_engine = blob_engine.clone();
            let handle = tokio::runtime::Handle::current();
            move || {
                cache
                    .open_blob(
                        &HELLOWORLD_BLOB_DIGEST,
                        HELLOWORLD_BLOB_CONTENTS.len() as u64,
                        blob_engine.as_ref(),
                        &handle,
                    )
                    .unwrap()
            }
        })
        .await
        .unwrap();

        assert_eq!(read_all(&file), HELLOWORLD_BLOB_CONTENTS.to_vec());
        assert!(!staging.exists());
    }

    /// Opening the same blob twice must yield descriptors for the same inode,
    /// since that is what makes guests share host pages.
    #[tokio::test]
    async fn repeated_open_is_the_same_file() {
        let dir = test_cache_dir();
        let blob_engine = blob_engine_with_helloworld().await;
        let cache = DaxCache::new(dir.path()).unwrap();

        let (a, b) = tokio::task::spawn_blocking({
            let cache = cache.clone();
            let blob_engine = blob_engine.clone();
            let handle = tokio::runtime::Handle::current();
            move || {
                let a = cache
                    .open_blob(
                        &HELLOWORLD_BLOB_DIGEST,
                        HELLOWORLD_BLOB_CONTENTS.len() as u64,
                        blob_engine.as_ref(),
                        &handle,
                    )
                    .unwrap();
                let b = cache
                    .open_blob(
                        &HELLOWORLD_BLOB_DIGEST,
                        HELLOWORLD_BLOB_CONTENTS.len() as u64,
                        blob_engine.as_ref(),
                        &handle,
                    )
                    .unwrap();
                (a, b)
            }
        })
        .await
        .unwrap();

        let (ma, mb) = (a.metadata().unwrap(), b.metadata().unwrap());
        assert_eq!((ma.dev(), ma.ino()), (mb.dev(), mb.ino()));
    }

    /// A second cache over the same directory must reuse the entry written by
    /// the first, rather than materializing its own copy. This is the property
    /// that lets separate frontends share pages.
    #[tokio::test]
    async fn separate_caches_share_one_entry() {
        let dir = test_cache_dir();
        let blob_engine = blob_engine_with_helloworld().await;

        let (a, b) = tokio::task::spawn_blocking({
            let dir = dir.path().to_path_buf();
            let blob_engine = blob_engine.clone();
            let handle = tokio::runtime::Handle::current();
            move || {
                let a = DaxCache::new(&dir)
                    .unwrap()
                    .open_blob(
                        &HELLOWORLD_BLOB_DIGEST,
                        HELLOWORLD_BLOB_CONTENTS.len() as u64,
                        blob_engine.as_ref(),
                        &handle,
                    )
                    .unwrap();
                let b = DaxCache::new(&dir)
                    .unwrap()
                    .open_blob(
                        &HELLOWORLD_BLOB_DIGEST,
                        HELLOWORLD_BLOB_CONTENTS.len() as u64,
                        blob_engine.as_ref(),
                        &handle,
                    )
                    .unwrap();
                (a, b)
            }
        })
        .await
        .unwrap();

        let (ma, mb) = (a.metadata().unwrap(), b.metadata().unwrap());
        assert_eq!(
            (ma.dev(), ma.ino()),
            (mb.dev(), mb.ino()),
            "expected both caches to resolve to one host file"
        );
    }

    /// Concurrent materializers must converge on the first inode published,
    /// rather than replacing the cache path underneath one another.
    #[tokio::test(flavor = "multi_thread")]
    async fn concurrent_caches_share_one_entry() {
        const NUM_MATERIALIZERS: usize = 8;

        let dir = test_cache_dir();
        let mut engine = snix_castore::blob_engine::MockBlobEngine::new();
        engine.expect_open_read().once().returning(|_, _| {
            Ok(Some(Box::new(TestReader(std::io::Cursor::new(
                HELLOWORLD_BLOB_CONTENTS.to_vec(),
            )))))
        });
        let blob_engine = Arc::new(engine);
        let barrier = Arc::new(std::sync::Barrier::new(NUM_MATERIALIZERS));

        let tasks = (0..NUM_MATERIALIZERS)
            .map(|_| {
                let dir = dir.path().to_path_buf();
                let blob_engine = blob_engine.clone();
                let barrier = barrier.clone();
                let handle = tokio::runtime::Handle::current();
                tokio::task::spawn_blocking(move || {
                    barrier.wait();
                    DaxCache::new(dir)
                        .unwrap()
                        .open_blob(
                            &HELLOWORLD_BLOB_DIGEST,
                            HELLOWORLD_BLOB_CONTENTS.len() as u64,
                            blob_engine.as_ref(),
                            &handle,
                        )
                        .unwrap()
                })
            })
            .collect::<Vec<_>>();

        let mut inode = None;
        for task in tasks {
            let metadata = task.await.unwrap().metadata().unwrap();
            let current = (metadata.dev(), metadata.ino());
            assert_eq!(*inode.get_or_insert(current), current);
        }
    }

    struct TestReader(std::io::Cursor<Vec<u8>>);

    impl tokio::io::AsyncRead for TestReader {
        fn poll_read(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
            buf: &mut tokio::io::ReadBuf<'_>,
        ) -> std::task::Poll<std::io::Result<()>> {
            std::pin::Pin::new(&mut self.0).poll_read(cx, buf)
        }
    }

    impl tokio::io::AsyncSeek for TestReader {
        fn start_seek(
            mut self: std::pin::Pin<&mut Self>,
            position: std::io::SeekFrom,
        ) -> std::io::Result<()> {
            std::pin::Pin::new(&mut self.0).start_seek(position)
        }

        fn poll_complete(
            mut self: std::pin::Pin<&mut Self>,
            cx: &mut std::task::Context<'_>,
        ) -> std::task::Poll<std::io::Result<u64>> {
            std::pin::Pin::new(&mut self.0).poll_complete(cx)
        }
    }

    impl snix_castore::blobstore::Reader for TestReader {}

    #[tokio::test]
    async fn corrupt_blob_does_not_publish_a_cache_entry() {
        let dir = test_cache_dir();
        let cache = DaxCache::new(dir.path()).unwrap();
        let mut engine = snix_castore::blob_engine::MockBlobEngine::new();
        engine.expect_open_read().once().returning(|_, _| {
            let mut bytes = HELLOWORLD_BLOB_CONTENTS.to_vec();
            bytes[0] ^= 1;
            Ok(Some(Box::new(TestReader(std::io::Cursor::new(bytes)))))
        });
        let handle = tokio::runtime::Handle::current();
        let err = tokio::task::spawn_blocking(move || {
            cache.open_blob(
                &HELLOWORLD_BLOB_DIGEST,
                HELLOWORLD_BLOB_CONTENTS.len() as u64,
                &engine,
                &handle,
            )
        })
        .await
        .unwrap()
        .unwrap_err();

        assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
        let entries: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(entries, [".locks"]);
    }

    #[tokio::test]
    async fn oversized_blob_does_not_publish_a_cache_entry() {
        let dir = test_cache_dir();
        let cache = DaxCache::new(dir.path()).unwrap();
        let staging = staging_of(dir.path(), &HELLOWORLD_BLOB_DIGEST);
        let expected_size = HELLOWORLD_BLOB_CONTENTS.len() as u64 - 1;
        let mut engine = snix_castore::blob_engine::MockBlobEngine::new();
        engine.expect_open_read().once().returning(move |_, size| {
            assert_eq!(size, Some(expected_size));
            Ok(Some(Box::new(TestReader(std::io::Cursor::new(
                HELLOWORLD_BLOB_CONTENTS.to_vec(),
            )))))
        });
        let handle = tokio::runtime::Handle::current();
        let err = tokio::task::spawn_blocking(move || {
            cache.open_blob(&HELLOWORLD_BLOB_DIGEST, expected_size, &engine, &handle)
        })
        .await
        .unwrap()
        .unwrap_err();

        assert_eq!(err.kind(), std::io::ErrorKind::InvalidData);
        assert!(published(dir.path()).is_empty());
        assert!(!staging.exists());
    }

    #[tokio::test]
    async fn missing_blob_is_an_error() {
        let dir = test_cache_dir();
        let blob_engine = Arc::new(gen_test_blob_engine()) as Arc<dyn BlobEngine>;
        let cache = DaxCache::new(dir.path()).unwrap();

        let err = tokio::task::spawn_blocking({
            let handle = tokio::runtime::Handle::current();
            move || {
                cache.open_blob(
                    &HELLOWORLD_BLOB_DIGEST,
                    HELLOWORLD_BLOB_CONTENTS.len() as u64,
                    blob_engine.as_ref(),
                    &handle,
                )
            }
        })
        .await
        .unwrap()
        .expect_err("expected a missing blob to fail");

        assert_eq!(err.kind(), std::io::ErrorKind::NotFound);

        // A failed materialization must not leave anything behind.
        let entries: Vec<_> = std::fs::read_dir(dir.path())
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(entries, [".locks"], "leftover files: {entries:?}");
    }

    #[test]
    fn a_busy_lock_has_a_bounded_wait_and_can_be_reused() {
        let temp = tempfile::NamedTempFile::new().unwrap();
        let first = temp.reopen().unwrap();
        let second = temp.reopen().unwrap();
        first.lock().unwrap();
        let err = lock_within(&second, Duration::from_millis(10)).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::WouldBlock);
        drop(first);
        lock_within(&second, Duration::ZERO).unwrap();
    }

    #[tokio::test]
    async fn stalled_materialization_cleans_staging_without_publishing() {
        use snix_castore::blob_engine::Error;

        struct Stalled;
        #[tonic::async_trait]
        impl BlobEngine for Stalled {
            async fn has(&self, _: &B3Digest) -> Result<bool, Error> {
                Ok(true)
            }
            async fn open_read(
                &self,
                _: &B3Digest,
                _: Option<u64>,
            ) -> Result<Option<Box<dyn snix_castore::blobstore::Reader>>, Error> {
                std::future::pending().await
            }
            async fn open_write<'a>(&'a self) -> Box<dyn snix_castore::blobstore::Writer + 'a> {
                unreachable!()
            }
        }

        let dir = test_cache_dir();
        let cache = DaxCache::new(dir.path()).unwrap();
        let temp = dir.path().join(".locks/fixture.tmp");
        let handle = tokio::runtime::Handle::current();
        let err = tokio::task::spawn_blocking({
            let temp = temp.clone();
            move || {
                cache.stage(
                    &HELLOWORLD_BLOB_DIGEST,
                    1,
                    &temp,
                    &Stalled,
                    &handle,
                    Duration::from_millis(10),
                )
            }
        })
        .await
        .unwrap()
        .unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::TimedOut);
        assert!(!temp.exists());
        assert!(list_generations(dir.path()).unwrap().is_empty());
    }
}
