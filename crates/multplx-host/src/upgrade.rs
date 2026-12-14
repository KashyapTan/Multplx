//! Version and ownership fences for the private host. The host stores these
//! records alongside its queues and effect reservations under the writer lease.
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Both names matter. A changed symlink and a replacement at the same path
/// are separate ways of invalidating an execution's launch identity.
#[derive(Clone, Debug, Eq, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Installation {
    pub path: PathBuf,
    pub resolved: PathBuf,
    pub version: String,
    pub origin: String,
    pub sha256: String,
    pub protocol: String,
}
