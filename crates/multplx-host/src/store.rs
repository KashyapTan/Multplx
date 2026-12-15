//! One publication point for a root and all of its serialized home handlers.
//!
//! A transaction includes the domain (including inboxes and pending sends),
//! leases, app receipt and projection invalidation. Only the renamed image is
//! authoritative. A staging file never authorizes a send, even when complete.
//! On restart the host must reconcile outstanding effects in the restored
//! domain before dispatch. The store does no external work on recovery.

mod disk;

use std::collections::{BTreeMap, BTreeSet};
use std::fs::File;
use std::io::{self, Read};
use std::path::Path;

use serde::{Deserialize, Serialize, de::DeserializeOwned};
use sha2::{Digest, Sha256};
use thiserror::Error;

use crate::protocol::VERSION;
use disk::{Disk, Root};

pub const SCHEMA: u32 = 1;
const REPLAY_LIMIT: u64 = 128;

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("Another writer owns this workspace. Reconnect to it.")]
    Busy,
    #[error("This request ID already has a different intent.")]
    Conflict,
    #[error("The host requires a separate, private workspace directory.")]
    Unsafe,
    #[error("The workspace format is incompatible with this host.")]
    Incompatible,
    #[error("Incomplete or damaged workspace. Preserve the original for recovery.")]
    Corrupt,
    #[error("Workspace ownership changed. Reconnect before continuing.")]
    Fenced,
    #[error("Invalid or stale home assignment.")]
    Assignment,
    #[error("The transaction exceeds the storage limit.")]
    Limit,
    #[error("Workspace I/O failed ({0}). Reopen to reconcile the last operation.")]
    Io(#[from] io::Error),
}

impl From<rustix::io::Errno> for StoreError {
    fn from(error: rustix::io::Errno) -> Self {
        Self::Io(error.into())
    }
}

type Result<T> = std::result::Result<T, StoreError>;

/// Home identities are stable through stop, archival and restart.
/// The domain supplies all homes, including retained, inactive assignments.
pub trait Domain: Clone + Serialize + DeserializeOwned {
    fn homes(&self) -> Vec<Home>;
}

#[derive(Clone, Debug, Serialize, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Home {
    pub id: String,
    pub parent: Option<String>,
    pub generation: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Lease {
    pub root_id: String,
    pub owner_id: String,
    pub epoch: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct HomeLease {
    pub home: Home,
    pub owner_id: String,
    pub epoch: u64,
    pub token: String,
}

#[derive(Clone, Debug, Serialize, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Receipt {
    pub cursor: u64,
    pub status: String,
    pub message: String,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Accepted {
    intent: String,
    receipt: Receipt,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Image<S> {
    schema: u32,
    wire: u32,
    root: Root,
    pid: u32,
    lease: Lease,
    homes: BTreeMap<String, HomeLease>,
    cursor: u64,
    receipts: BTreeMap<String, Accepted>,
    state: S,
}

/// Exclusive by construction. Acquire once, serialize local changes through
/// &mut self, and release any application mutex before provider interactions.
pub struct Store<S> {
    disk: Disk,
    image: Image<S>,
    epoch_start: u64,
}

fn digest(bytes: &[u8]) -> String {
    format!("{:x}", Sha256::digest(bytes))
}

fn nonce() -> Result<String> {
    let mut bytes = [0; 32];
    File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(digest(&bytes))
}

fn intent(request: &impl Serialize) -> Result<String> {
    let mut value = serde_json::to_value(request).map_err(|_| StoreError::Corrupt)?;
    value.sort_all_objects();
    Ok(digest(
        &serde_json::to_vec(&value).map_err(|_| StoreError::Corrupt)?,
    ))
}

fn valid_id(id: &str) -> bool {
    !id.trim().is_empty() && id.len() <= 1024 && !id.contains(char::is_control)
}

fn assignments(state: &impl Domain, root: &str) -> Result<BTreeMap<String, Home>> {
    let mut homes = BTreeMap::new();
    for home in state.homes() {
        if !valid_id(&home.id)
            || home.generation == 0
            || (home.id == root) != home.parent.is_none()
            || homes.insert(home.id.clone(), home).is_some()
        {
            return Err(StoreError::Assignment);
        }
    }
    if !homes.contains_key(root) {
        return Err(StoreError::Assignment);
    }
    // Every chain must reach the one root. Memoize verified paths to avoid
    // quadratic startup on deeply nested assignments.
    let mut verified = BTreeSet::from([root]);
    for home in homes.values() {
        let mut path = BTreeSet::new();
        let mut current = home;
        while !verified.contains(current.id.as_str()) {
            if !path.insert(current.id.as_str()) {
                return Err(StoreError::Assignment);
            }
            current = current
                .parent
                .as_ref()
                .and_then(|parent| homes.get(parent))
                .ok_or(StoreError::Assignment)?;
        }
        verified.append(&mut path);
    }
    Ok(homes)
}

impl<S: Domain> Image<S> {
    fn validate(&self, root: &Root) -> Result<()> {
        if self.schema != SCHEMA || self.wire != VERSION {
            return Err(StoreError::Incompatible);
        }
        if self.root != *root {
            return Err(StoreError::Fenced);
        }
        let homes = assignments(&self.state, &self.lease.root_id)?;
        let mut tokens = BTreeSet::new();
        let mut cursors = BTreeSet::new();
        if self.pid == 0
            || self.lease.epoch == 0
            || self.lease.owner_id.is_empty()
            || homes.len() != self.homes.len()
            || self.homes.iter().any(|(id, lease)| {
                homes.get(id) != Some(&lease.home)
                    || lease.owner_id != self.lease.owner_id
                    || lease.epoch != self.lease.epoch
                    || lease.token.is_empty()
                    || !tokens.insert(&lease.token)
            })
            || self.receipts.iter().any(|(id, accepted)| {
                !valid_id(id)
                    || accepted.intent.len() != 64
                    || accepted.receipt.cursor == 0
                    || accepted.receipt.cursor > self.cursor
                    || !cursors.insert(accepted.receipt.cursor)
            })
        {
            return Err(StoreError::Corrupt);
        }
        Ok(())
    }

    fn bind(&mut self) -> Result<()> {
        let homes = assignments(&self.state, &self.lease.root_id)?;
        for (id, old) in &self.homes {
            let next = homes.get(id).ok_or(StoreError::Assignment)?;
            if next.generation < old.home.generation
                || (next.parent != old.home.parent && next.generation == old.home.generation)
            {
                return Err(StoreError::Assignment);
            }
        }
        for (id, home) in homes {
            if self
                .homes
                .get(&id)
                .is_some_and(|old| old.home == home && old.epoch == self.lease.epoch)
            {
                continue;
            }
            self.homes.insert(
                id,
                HomeLease {
                    home,
                    owner_id: self.lease.owner_id.clone(),
                    epoch: self.lease.epoch,
                    token: nonce()?,
                },
            );
        }
        Ok(())
    }
}

impl<S: Domain> Store<S> {
    /// A new owner always publishes a fresh epoch before serving a client.
    /// The prior domain is preserved byte-for-value, never reinitialized.
    pub fn open(path: &Path, init: impl FnOnce(&Lease) -> S) -> Result<Self> {
        let (mut disk, previous) = Disk::open::<S>(path)?;
        let mut image = match previous {
            Some(mut image) => {
                image.lease.epoch = image.lease.epoch.checked_add(1).ok_or(StoreError::Limit)?;
                image.lease.owner_id = nonce()?;
                image.pid = std::process::id();
                image
            }
            None => {
                let lease = Lease {
                    root_id: nonce()?,
                    owner_id: nonce()?,
                    epoch: 1,
                };
                Image {
                    schema: SCHEMA,
                    wire: VERSION,
                    root: disk.root.clone(),
                    pid: std::process::id(),
                    state: init(&lease),
                    lease,
                    homes: BTreeMap::new(),
                    cursor: 0,
                    receipts: BTreeMap::new(),
                }
            }
        };
        image.bind()?;
        disk.publish(&image)?;
        Ok(Self {
            disk,
            epoch_start: image.cursor,
            image,
        })
    }

    pub fn state(&self) -> &S {
        &self.image.state
    }

    pub fn lease(&self) -> &Lease {
        &self.image.lease
    }

    pub fn cursor(&self) -> u64 {
        self.image.cursor
    }

    pub fn home_lease(&self, id: &str) -> Option<&HomeLease> {
        self.image.homes.get(id)
    }

    /// Check ownership at the point of an external effect. The controller's
    /// random lifetime nonce lives in the locked image, never a PID lookup.
    pub fn verify(&self) -> Result<()> {
        if std::process::id() != self.image.pid {
            return Err(StoreError::Fenced);
        }
        self.disk.verify()
    }

    /// Each committed mutation emits precisely one "changed" invalidation.
    /// Their contiguous cursor range is the compact durable outbox. An owner
    /// change, gap or future cursor requires a fresh snapshot instead.
    pub fn replay(&self, owner_id: &str, after: u64) -> Result<Option<Vec<u64>>> {
        self.verify()?;
        if owner_id != self.lease().owner_id
            || after < self.epoch_start
            || after > self.cursor()
            || self.cursor() - after > REPLAY_LIMIT
        {
            return Ok(None);
        }
        Ok(Some((after..self.cursor()).map(|n| n + 1).collect()))
    }

    /// IDs here belong to the authenticated app caller. Provider tool
    /// receipts belong to the domain, scoped by the verified execution.
    pub fn lookup(&self, id: &str, request: &impl Serialize) -> Result<Option<Receipt>> {
        self.verify()?;
        if !valid_id(id) {
            return Err(StoreError::Conflict);
        }
        match self.image.receipts.get(id) {
            None => Ok(None),
            Some(entry) if entry.intent == intent(request)? => Ok(Some(entry.receipt.clone())),
            Some(_) => Err(StoreError::Conflict),
        }
    }

    pub fn accept(
        &mut self,
        id: &str,
        request: &impl Serialize,
        next: S,
        status: &str,
        message: &str,
    ) -> Result<Receipt> {
        if let Some(receipt) = self.lookup(id, request)? {
            return Ok(receipt);
        }
        let receipt = Receipt {
            cursor: self.cursor().checked_add(1).ok_or(StoreError::Limit)?,
            status: status.to_owned(),
            message: message.to_owned(),
        };
        let accepted = Accepted {
            intent: intent(request)?,
            receipt: receipt.clone(),
        };
        self.advance(next, Some((id.to_owned(), accepted)))?;
        Ok(receipt)
    }

    pub fn commit(&mut self, next: S) -> Result<u64> {
        self.verify()?;
        self.advance(next, None)
    }

    fn advance(&mut self, next: S, accepted: Option<(String, Accepted)>) -> Result<u64> {
        let mut image = Image {
            state: next,
            cursor: self.cursor().checked_add(1).ok_or(StoreError::Limit)?,
            ..self.image.clone()
        };
        if let Some((id, entry)) = accepted {
            image.receipts.insert(id, entry);
        }
        image.bind()?;
        self.disk.publish(&image)?;
        self.image = image;
        Ok(self.cursor())
    }
}

/// Ensure the final directory is private. No symlinks, shell expansion or
/// caller-supplied traversal. Missing components are created with mode 0700.
pub fn private_directory(path: &Path) -> Result<()> {
    private_directory_handle(path, true).map(drop)
}

#[cfg(test)]
mod tests;

pub(crate) fn private_directory_handle(path: &Path, create: bool) -> Result<File> {
    disk::directory(path, create)
}
