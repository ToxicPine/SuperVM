//! Building an index by walking a set of roots through the directory service.
//!
//! This is the offline half of the shared index: it resolves the whole closure
//! of the given roots once — every directory fetched, every declaration
//! evaluated — assigns each distinct identity a dense inode number, and hands
//! the result to [write_bounded]. Assigning inodes here, at build time, is what
//! frees a serving daemon from ever fetching a directory or replicating this
//! metadata on its heap.

use std::{collections::HashMap, sync::Arc};

use snix_castore::{
    B3Digest, Node, PathComponent,
    attrs::{AttrTree, read_declaration},
    directoryservice::DirectoryService,
    fs::index::{
        DIRENT_SIZE, HEADER_SIZE, INODE_BASE, MAX_PUBLISHED_BYTES, RECORD_SIZE, RecordAttrs,
        RecordSpec, write_bounded,
    },
};

/// A root to index: its basename, its node, and what the tree declares about
/// itself (the attribute subtree applying at and below it).
pub(crate) type Root = (PathComponent, Node, Arc<AttrTree>);

#[derive(Debug, thiserror::Error)]
pub enum BuildError {
    #[error("resolving directory {digest}: {source}")]
    DirectoryService {
        digest: B3Digest,
        #[source]
        source: snix_castore::directoryservice::Error,
    },
    #[error("directory {0} is referenced but not in the store; the index would be incomplete")]
    Incomplete(B3Digest),
    #[error("the index would hold {0} inodes, more than can be addressed")]
    TooManyInodes(usize),
    #[error("metadata index exceeds 256 MiB")]
    IndexTooLarge,
}

/// What distinguishes one inode from another: exactly the keys the inode tracker
/// uses, so the index and a live tracker agree on which nodes share an inode.
#[derive(PartialEq, Eq, Hash)]
enum Identity {
    /// digest, executable, declared-subtree identity
    File(B3Digest, bool, B3Digest),
    /// digest, declared-subtree identity
    Directory(B3Digest, B3Digest),
    /// target
    Symlink(bytes::Bytes),
}

/// Resolves the given attributes at a node into what the format stores: the DAX
/// hint and the served extended attributes, sorted by name.
fn record_attrs(attrs: &AttrTree) -> RecordAttrs {
    let na = attrs.attrs();
    RecordAttrs {
        dax: na.dax,
        xattrs: na
            .xattrs
            .iter()
            .map(|(name, value)| (name.as_bytes().to_vec(), value.to_vec()))
            .collect(),
    }
}

/// A directory awaiting expansion: the record it will populate, and the digest
/// and declared subtree to expand it with.
struct Pending {
    record: usize,
    digest: B3Digest,
    attrs: Arc<AttrTree>,
}

/// Lower bound on the serialized size. Charge before retaining traversal state.
struct FixedBudget(usize);

impl FixedBudget {
    fn new() -> Self {
        Self(MAX_PUBLISHED_BYTES - HEADER_SIZE)
    }

    fn charge(&mut self, bytes: usize) -> Result<(), BuildError> {
        self.0 = self.0.checked_sub(bytes).ok_or(BuildError::IndexTooLarge)?;
        Ok(())
    }
}

#[derive(Default)]
struct Builder {
    records: Vec<RecordSpec>,
    identities: HashMap<Identity, usize>,
    queue: std::collections::VecDeque<Pending>,
}

impl Builder {
    /// Assigns `node` its inode, allocating a fresh one the first time an
    /// identity is seen and returning the existing one otherwise. A newly
    /// allocated directory is queued for expansion.
    fn intern(
        &mut self,
        node: &Node,
        attrs: Arc<AttrTree>,
        budget: &mut FixedBudget,
    ) -> Result<u64, BuildError> {
        let identity = match node {
            Node::File {
                digest, executable, ..
            } => Identity::File(*digest, *executable, *attrs.id()),
            Node::Directory { digest, .. } => Identity::Directory(*digest, *attrs.id()),
            Node::Symlink { target } => Identity::Symlink(target.clone().into()),
        };

        if let Some(&record) = self.identities.get(&identity) {
            return Ok(INODE_BASE + record as u64);
        }

        budget.charge(RECORD_SIZE)?;
        let record = self.records.len();
        let spec = match node {
            Node::File {
                digest,
                size,
                executable,
            } => RecordSpec::File {
                digest: *digest,
                size: *size,
                executable: *executable,
                attrs: record_attrs(&attrs),
            },
            Node::Directory { digest, size } => {
                self.queue.push_back(Pending {
                    record,
                    digest: *digest,
                    attrs: attrs.clone(),
                });
                RecordSpec::Directory {
                    digest: *digest,
                    size: *size,
                    attrs: record_attrs(&attrs),
                    children: Vec::new(),
                }
            }
            Node::Symlink { target } => RecordSpec::Symlink {
                target: target.as_ref().to_vec(),
            },
        };

        self.records.push(spec);
        self.identities.insert(identity, record);
        Ok(INODE_BASE + record as u64)
    }
}

/// Builds an index over `roots`, resolving their whole closure through
/// `directory_service`, and returns the serialized bytes.
///
/// Roots are indexed in basename order and each directory's children in their
/// stored (sorted) order, so the walk — and therefore the output — is a
/// deterministic function of the store's contents.
pub(crate) async fn build_from_roots<DS>(
    directory_service: &DS,
    roots: impl IntoIterator<Item = Root>,
) -> Result<Vec<u8>, BuildError>
where
    DS: DirectoryService + ?Sized,
{
    let mut budget = FixedBudget::new();
    let mut sorted_roots = Vec::new();
    for root in roots {
        budget.charge(DIRENT_SIZE)?;
        sorted_roots.push(root);
    }
    sorted_roots.sort_by(|a, b| a.0.cmp(&b.0));

    let mut builder = Builder::default();
    let mut root_entries = Vec::new();
    for (name, node, attrs) in sorted_roots {
        let ino = builder.intern(&node, attrs, &mut budget)?;
        root_entries.push((name.as_ref().to_vec(), ino));
    }

    // Expand queued directories in first-encounter (FIFO) order.
    while let Some(pending) = builder.queue.pop_front() {
        let directory = directory_service
            .get(&pending.digest)
            .await
            .map_err(|source| BuildError::DirectoryService {
                digest: pending.digest,
                source,
            })?
            .ok_or(BuildError::Incomplete(pending.digest))?;

        let mut children = Vec::new();
        for (name, node) in directory.into_nodes() {
            budget.charge(DIRENT_SIZE)?;
            let child_attrs = pending.attrs.child(&name);
            let ino = builder.intern(&node, child_attrs, &mut budget)?;
            children.push((name.as_ref().to_vec(), ino));
        }

        if let RecordSpec::Directory { children: slot, .. } = &mut builder.records[pending.record] {
            *slot = children;
        }
    }

    if u32::try_from(builder.records.len()).is_err() {
        return Err(BuildError::TooManyInodes(builder.records.len()));
    }

    write_bounded(&builder.records, &root_entries, MAX_PUBLISHED_BYTES)
        .ok_or(BuildError::IndexTooLarge)
}

/// Builds an index over `roots`, resolving what each root declares about itself
/// from the file named by `fsmeta_path` inside it, exactly as the serving
/// filesystem would.
///
/// This is the convenience the index builders reach for: the caller supplies the
/// roots (from a `PathInfoService`, or the children of a directory) and the
/// declaration convention, and this reads and evaluates each declaration through
/// the blob and directory services before walking. A declaration that is
/// missing, unreadable or malformed yields the empty declaration, just as it
/// does when serving.
pub async fn build_from_root_nodes<BE, DS>(
    blob_engine: &BE,
    directory_service: &DS,
    roots: impl IntoIterator<Item = (PathComponent, Node)>,
    fsmeta_path: Option<&snix_castore::Path>,
) -> Result<Vec<u8>, BuildError>
where
    BE: snix_castore::blob_engine::BlobEngine + ?Sized,
    DS: DirectoryService + ?Sized,
{
    let mut resolved = Vec::new();
    let mut budget = FixedBudget::new();
    for (name, node) in roots {
        budget.charge(DIRENT_SIZE)?;
        let attrs = resolve_declaration(blob_engine, directory_service, &node, fsmeta_path).await;
        resolved.push((name, node, attrs));
    }
    build_from_roots(directory_service, resolved).await
}

/// Reads what `root_node` declares about itself, from `fsmeta_path` inside it.
///
/// Everything about it is a hint, so every failure — no path configured, no such
/// file, unreadable, oversized, unparseable — yields the empty declaration.
async fn resolve_declaration<BE, DS>(
    blob_engine: &BE,
    directory_service: &DS,
    root_node: &Node,
    fsmeta_path: Option<&snix_castore::Path>,
) -> Arc<AttrTree>
where
    BE: snix_castore::blob_engine::BlobEngine + ?Sized,
    DS: DirectoryService + ?Sized,
{
    let Some(fsmeta_path) = fsmeta_path else {
        return AttrTree::empty();
    };
    match read_declaration(blob_engine, directory_service, root_node, fsmeta_path).await {
        Ok(Some(tree)) => tree,
        Ok(None) => AttrTree::empty(),
        Err(err) => {
            tracing::debug!(%err, "ignoring filesystem attribute declaration");
            AttrTree::empty()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use snix_castore::fs::index::{Record, SharedIndex};
    use snix_castore::{Directory, Node, PathComponent, attrs::ATTR_DAX};

    fn blob(n: u8) -> B3Digest {
        B3Digest::try_from(&[n; 32][..]).unwrap()
    }

    fn file(digest: B3Digest, executable: bool) -> Node {
        Node::File {
            digest,
            size: 1,
            executable,
        }
    }

    fn dir_node(d: &Directory) -> Node {
        Node::Directory {
            digest: d.digest(),
            size: d.size(),
        }
    }

    fn pc(s: &str) -> PathComponent {
        s.try_into().unwrap()
    }

    async fn service_with(dirs: Vec<Directory>) -> impl DirectoryService {
        let ds = snix_castore::utils::gen_test_directory_service();
        for d in dirs {
            ds.put(d).await.unwrap();
        }
        ds
    }

    #[tokio::test]
    async fn walks_a_tree_and_dedups_by_identity() {
        // sub/ holds a symlink; root holds a file and sub. The same blob appears
        // as root/f and sub/f, so the two must share one inode.
        let sub = Directory::try_from_iter([
            (
                pc("s"),
                Node::Symlink {
                    target: "elsewhere".try_into().unwrap(),
                },
            ),
            (pc("f"), file(blob(7), false)),
        ])
        .unwrap();
        let root = Directory::try_from_iter([
            (pc("f"), file(blob(7), false)),
            (pc("sub"), dir_node(&sub)),
        ])
        .unwrap();

        let ds = service_with(vec![sub.clone(), root.clone()]).await;
        let roots = vec![(pc("r"), dir_node(&root), AttrTree::empty())];
        let bytes = build_from_roots(&ds, roots).await.expect("build");
        let idx = SharedIndex::from_bytes(bytes).expect("valid");

        let r = idx.lookup_root(b"r").expect("root present");
        let f = idx.lookup_child(r, b"f").expect("root/f");
        let sub_ino = idx.lookup_child(r, b"sub").expect("root/sub");
        let f2 = idx.lookup_child(sub_ino, b"f").expect("sub/f");
        assert_eq!(f, f2, "identical files must share an inode");

        assert!(matches!(idx.record(f), Some(Record::File { .. })));
        let s = idx.lookup_child(sub_ino, b"s").expect("sub/s");
        assert!(matches!(
            idx.record(s),
            Some(Record::Symlink { target }) if target == b"elsewhere",
        ));
    }

    #[tokio::test]
    async fn the_same_store_builds_byte_identically() {
        let d = Directory::try_from_iter([(pc("a"), file(blob(1), false))]).unwrap();
        let roots = || vec![(pc("p"), dir_node(&d), AttrTree::empty())];

        let ds = service_with(vec![d.clone()]).await;
        let a = build_from_roots(&ds, roots()).await.unwrap();
        let b = build_from_roots(&ds, roots()).await.unwrap();
        assert_eq!(a, b, "the same store must produce the same bytes");
    }

    #[tokio::test]
    async fn declared_attributes_split_an_inode() {
        // Two directories a/ and b/ both hold the same blob as `f`, but the
        // declaration marks only a/f for DAX. They must not share an inode.
        let a = Directory::try_from_iter([(pc("f"), file(blob(3), false))]).unwrap();
        let b = Directory::try_from_iter([(pc("f"), file(blob(3), false))]).unwrap();
        let root =
            Directory::try_from_iter([(pc("a"), dir_node(&a)), (pc("b"), dir_node(&b))]).unwrap();

        let ds = service_with(vec![a.clone(), b.clone(), root.clone()]).await;
        let declared = AttrTree::parse(format!("{ATTR_DAX} a/f\n").as_bytes()).unwrap();
        let roots = vec![(pc("r"), dir_node(&root), declared)];
        let idx = SharedIndex::from_bytes(build_from_roots(&ds, roots).await.unwrap()).unwrap();

        let r = idx.lookup_root(b"r").unwrap();
        let a_ino = idx.lookup_child(r, b"a").unwrap();
        let b_ino = idx.lookup_child(r, b"b").unwrap();
        let a_f = idx.lookup_child(a_ino, b"f").unwrap();
        let b_f = idx.lookup_child(b_ino, b"f").unwrap();

        assert_ne!(a_f, b_f, "different declarations must not share an inode");
        assert!(matches!(
            idx.record(a_f),
            Some(Record::File { dax: true, .. })
        ));
        assert!(matches!(
            idx.record(b_f),
            Some(Record::File { dax: false, .. })
        ));
    }

    #[tokio::test]
    async fn a_missing_directory_is_an_error() {
        // A root pointing at a directory that was never persisted.
        let ds = snix_castore::utils::gen_test_directory_service();
        let roots = vec![(
            pc("r"),
            Node::Directory {
                digest: blob(9),
                size: 1,
            },
            AttrTree::empty(),
        )];
        assert!(matches!(
            build_from_roots(&ds, roots).await,
            Err(BuildError::Incomplete(_)),
        ));
    }

    #[test]
    fn fixed_budget_accepts_exact_fit_then_refuses_more_work() {
        let mut budget = FixedBudget(RECORD_SIZE + DIRENT_SIZE);
        budget.charge(RECORD_SIZE).unwrap();
        budget.charge(DIRENT_SIZE).unwrap();
        assert!(matches!(budget.charge(1), Err(BuildError::IndexTooLarge)));
    }
}
