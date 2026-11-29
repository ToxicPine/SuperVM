//! SuperVM's host-side filesystem tooling built on Castore storage and FUSE.

pub mod dax;
pub mod dax_policy;
pub mod index;

#[cfg(all(test, target_os = "linux"))]
mod index_tests;
