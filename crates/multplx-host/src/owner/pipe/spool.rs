//! A partial large line may outlive many polls. Keep the raw bytes off the
//! heap until the LF has arrived, in an anonymous file with no durable path.
//! A full temporary volume must not turn a completed tool into an interruption.
use std::{
    fs::File,
    io::{self, ErrorKind, Read, Seek, Write},
    sync::atomic::{AtomicUsize, Ordering},
};

// Charge both disk and fallback buffers to the same process-wide account.
// Includes completed lines until the adapter has consumed their projection.
// Bounds are independent of the number of concurrent provider executions.
const MAX_PENDING: usize = 256 * 1024 * 1024;
static PENDING: AtomicUsize = AtomicUsize::new(0);

#[derive(Default)]
struct Lease(usize);

impl Lease {
    fn grow(&mut self, bytes: usize) -> io::Result<()> {
        let mut used = PENDING.load(Ordering::Relaxed);
        loop {
            let next = used
                .checked_add(bytes)
                .filter(|&n| n <= MAX_PENDING)
                .ok_or(ErrorKind::FileTooLarge)?;
            match PENDING.compare_exchange_weak(used, next, Ordering::Relaxed, Ordering::Relaxed) {
                Ok(_) => break,
                Err(current) => used = current,
            }
        }
        self.0 += bytes;
        Ok(())
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        if self.0 != 0 {
            PENDING.fetch_sub(self.0, Ordering::Relaxed);
        }
    }
}

pub(crate) struct Frame {
    bytes: Vec<u8>,
    _lease: Lease,
}

impl std::ops::Deref for Frame {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        &self.bytes
    }
}

impl Frame {
    pub(super) fn inline(bytes: Vec<u8>) -> Self {
        Self {
            bytes,
            _lease: Lease::default(),
        }
    }

    pub(crate) fn into_bytes(self) -> Vec<u8> {
        self.bytes
    }
}

pub(super) struct Spool {
    file: Option<File>,
    memory: Vec<u8>,
    lease: Lease,
}

impl Spool {
    pub(super) fn new() -> Self {
        Self {
            file: tempfile::tempfile().ok(),
            memory: vec![],
            lease: Lease::default(),
        }
    }

    pub(super) fn len(&self) -> usize {
        self.lease.0
    }

    pub(super) fn append(&mut self, bytes: &[u8]) -> io::Result<()> {
        let prefix = self.len();
        self.lease.grow(bytes.len())?;
        if let Some(file) = &mut self.file {
            if file.write_all(bytes).is_ok() {
                return Ok(());
            }
            // write_all can leave a partial suffix. Recover only bytes from
            // previous successful writes, then append the whole current chunk.
            self.materialize(prefix)?;
        }
        self.memory
            .try_reserve(bytes.len())
            .map_err(|_| ErrorKind::OutOfMemory)?;
        self.memory.extend_from_slice(bytes);
        Ok(())
    }

    fn materialize(&mut self, len: usize) -> io::Result<()> {
        if let Some(mut file) = self.file.take()
            && len != 0
        {
            self.memory
                .try_reserve_exact(len)
                .map_err(|_| ErrorKind::OutOfMemory)?;
            self.memory.resize(len, 0);
            file.rewind()?;
            file.read_exact(&mut self.memory)?;
        }
        Ok(())
    }

    pub(super) fn finish(mut self) -> io::Result<Frame> {
        self.materialize(self.len())?;
        Ok(Frame {
            bytes: self.memory,
            _lease: self.lease,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unavailable_storage_and_failed_appends_keep_the_exact_line() {
        let mut spool = Spool::new();
        spool.file = None;
        spool.append(b"one").unwrap();
        spool.append(b"two").unwrap();
        assert_eq!(&*spool.finish().unwrap(), b"onetwo");

        let mut spool = Spool::new();
        spool.append(b"one").unwrap();
        let mut readonly = tempfile::NamedTempFile::new().unwrap();
        readonly.write_all(b"onepartial").unwrap();
        spool.file = Some(File::open(readonly.path()).unwrap());
        spool.append(b"two").unwrap();
        assert_eq!(&*spool.finish().unwrap(), b"onetwo");
        let mut lease = Lease::default();
        assert_eq!(
            lease.grow(MAX_PENDING + 1).unwrap_err().kind(),
            ErrorKind::FileTooLarge
        );
        assert_eq!(lease.0, 0);
    }
}
