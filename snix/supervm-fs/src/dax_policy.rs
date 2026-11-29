//! Versioned operator input for per-worker DAX eligibility.
use std::io::{self, Read};

use serde::Deserialize;
use snix_castore::{B3Digest, fs::dax::DigestPolicy};

const MAX_POLICY_BYTES: u64 = 64 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PolicyDocument {
    version: u32,
    #[serde(default)]
    allow: Vec<String>,
    #[serde(default)]
    deny: Vec<String>,
}

/// Resolve the same immutable policy for inspection and serving.
pub fn load(
    path: Option<&std::path::Path>,
    allow: Vec<B3Digest>,
    deny: Vec<B3Digest>,
) -> io::Result<DigestPolicy> {
    let mut policy = match path {
        Some(path) => {
            if !std::fs::metadata(path)?.is_file() {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "DAX policy must be a regular file",
                ));
            }
            read_policy(std::fs::File::open(path)?)?
        }
        None => DigestPolicy::default(),
    };
    policy.allow.extend(allow);
    policy.deny.extend(deny);
    Ok(policy)
}

fn read_policy(source: impl Read) -> io::Result<DigestPolicy> {
    let mut data = Vec::new();
    source.take(MAX_POLICY_BYTES + 1).read_to_end(&mut data)?;
    if data.len() as u64 > MAX_POLICY_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "DAX policy exceeds 64 KiB",
        ));
    }
    let document: PolicyDocument = serde_json::from_slice(&data)?;
    if document.version != 1 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "unsupported DAX policy version",
        ));
    }
    Ok(DigestPolicy {
        allow: parse_digests(document.allow)?,
        deny: parse_digests(document.deny)?,
    })
}

fn parse_digests(values: Vec<String>) -> io::Result<std::collections::HashSet<B3Digest>> {
    values
        .iter()
        .map(|s| {
            s.parse()
                .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_versioned_policy_and_rejects_invalid_documents() {
        let digest = B3Digest::EMPTY;
        let both = format!(r#"{{"version":1,"allow":["{digest}"],"deny":["{digest}"]}}"#);
        let policy = read_policy(both.as_bytes()).unwrap();
        assert_eq!(policy.allow.len(), 1);
        assert!(!policy.decide(&digest, true, true).permits());
        for input in [
            r#"{"version":2}"#,
            r#"{"version":1,"unknown":[]}"#,
            r#"{"version":1,"allow":["malformed"]}"#,
            r#"{"version":1,"version":1}"#,
        ] {
            assert!(read_policy(input.as_bytes()).is_err(), "{input}");
        }
        let oversized = std::io::repeat(b' ').take(MAX_POLICY_BYTES + 1);
        assert_eq!(
            read_policy(oversized).err().unwrap().to_string(),
            "DAX policy exceeds 64 KiB"
        );
    }
}
