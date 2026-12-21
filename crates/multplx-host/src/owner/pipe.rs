//! Deadline-bounded, nonblocking anonymous pipes. The reader owns the
//! incomplete line across timeouts so a slow sender can't splice frames.
use std::io::{self, ErrorKind};
use std::os::fd::AsFd;
use std::time::Instant;

use rustix::event::{PollFd, PollFlags, Timespec, poll};
use rustix::fs::{OFlags, fcntl_getfl, fcntl_setfl};
use rustix::io::{Errno, read, write};

pub(super) const MAX: usize = 1 << 20;

pub(crate) fn nonblocking(fd: &impl AsFd) -> io::Result<()> {
    fcntl_setfl(fd, fcntl_getfl(fd)? | OFlags::NONBLOCK)?;
    Ok(())
}

fn wait(fd: &impl AsFd, event: PollFlags, until: Instant) -> io::Result<bool> {
    while let Some(left) = until.checked_duration_since(Instant::now()) {
        let mut fds = [PollFd::new(fd, event)];
        let timeout = Timespec::try_from(left).map_err(|_| ErrorKind::InvalidInput)?;
        match poll(&mut fds, Some(&timeout)) {
            Err(Errno::INTR) => continue,
            result => return Ok(result? != 0),
        }
    }
    Ok(false)
}

pub(crate) fn send(fd: &impl AsFd, mut data: &[u8], until: Instant) -> io::Result<()> {
    while !data.is_empty() {
        match write(fd, data) {
            Ok(0) => return Err(ErrorKind::WriteZero.into()),
            Ok(n) => data = &data[n..],
            Err(Errno::INTR) => {}
            Err(Errno::AGAIN) if wait(fd, PollFlags::OUT, until)? => {}
            Err(Errno::AGAIN) => return Err(ErrorKind::TimedOut.into()),
            Err(err) => return Err(err.into()),
        }
        if !data.is_empty() && Instant::now() >= until {
            return Err(ErrorKind::TimedOut.into());
        }
    }
    Ok(())
}

pub(crate) struct Lines<F> {
    fd: F,
    pending: Vec<u8>,
    offset: usize,
    limit: usize,
}

impl<F: AsFd> Lines<F> {
    pub(crate) fn new(fd: F, limit: usize) -> io::Result<Self> {
        nonblocking(&fd)?;
        Ok(Self {
            fd,
            pending: vec![],
            offset: 0,
            limit,
        })
    }

    // A provider can echo a large prompt before it finishes reading it.
    // Drain at most one frame while waiting for the write acknowledgement.
    pub(super) fn prefetch(&mut self) -> io::Result<()> {
        let mut buf = [0; 8192];
        while self.pending.len() <= self.limit {
            match read(&self.fd, &mut buf) {
                Ok(0) | Err(Errno::AGAIN) => break,
                Ok(n) => self.pending.extend_from_slice(&buf[..n]),
                Err(Errno::INTR) => continue,
                Err(err) => return Err(err.into()),
            }
        }
        Ok(())
    }

    // Once the owner has closed the command channel, protocol delivery is
    // finished. Keep the relay moving without retaining any more frames.
    pub(super) fn discard_until(
        &mut self,
        until: Instant,
        remaining: &mut usize,
    ) -> io::Result<()> {
        *remaining = remaining.saturating_sub(self.pending.len() - self.offset);
        self.pending.clear();
        self.offset = 0;
        let mut buf = [0; 16384];
        while *remaining > 0 && Instant::now() < until {
            let count = (*remaining).min(buf.len());
            match read(&self.fd, &mut buf[..count]) {
                Ok(0) => *remaining = 0,
                Ok(n) => *remaining -= n,
                Err(Errno::INTR) => (),
                Err(Errno::AGAIN) if wait(&self.fd, PollFlags::IN, until)? => (),
                Err(Errno::AGAIN) => break,
                Err(error) => return Err(error.into()),
            }
        }
        Ok(())
    }

    // A single local CLI report is delimited by EOF, not by a line ending.
    // Never expose these bytes to the streaming protocol's frame decoder.
    pub(super) fn report(&self, output: &mut Vec<u8>, until: Instant) -> io::Result<bool> {
        let mut buf = [0; 8192];
        while Instant::now() < until {
            match read(&self.fd, &mut buf) {
                Ok(0) => return Ok(true),
                Ok(n) if output.len() + n <= 64 * 1024 => output.extend_from_slice(&buf[..n]),
                Ok(_) => return Err(ErrorKind::InvalidData.into()),
                Err(Errno::INTR) => (),
                Err(Errno::AGAIN) if wait(&self.fd, PollFlags::IN, until)? => (),
                Err(Errno::AGAIN) => break,
                Err(error) => return Err(error.into()),
            }
        }
        Ok(false)
    }

    pub(crate) fn next(&mut self, until: Instant) -> io::Result<Option<Vec<u8>>> {
        self.next_bounded(until, self.limit)
    }

    pub(crate) fn next_bounded(
        &mut self,
        until: Instant,
        limit: usize,
    ) -> io::Result<Option<Vec<u8>>> {
        let mut buf = [0; 8192];
        let mut scanned = self.offset;
        loop {
            if let Some(pos) = self.pending[scanned..].iter().position(|b| *b == b'\n') {
                let end = scanned + pos;
                if end - self.offset > limit {
                    return Err(ErrorKind::FileTooLarge.into());
                }
                if end - self.offset > MAX {
                    // Hand off the large frame allocation, retaining only
                    // the unread suffix for the next (possibly small) line.
                    let rest = self.pending.split_off(end + 1);
                    let mut line = std::mem::replace(&mut self.pending, rest);
                    line.truncate(end);
                    line.drain(..self.offset);
                    self.offset = 0;
                    return Ok(Some(line));
                }
                let line = self.pending[self.offset..end].to_vec();
                self.offset = end + 1;
                return Ok(Some(line));
            }
            if self.offset != 0 {
                self.pending.drain(..self.offset);
                self.offset = 0;
            }
            scanned = self.pending.len();
            if scanned > limit {
                return Err(ErrorKind::FileTooLarge.into());
            }
            match read(&self.fd, &mut buf) {
                Ok(0) if scanned == 0 => return Err(ErrorKind::UnexpectedEof.into()),
                Ok(0) => return Err(ErrorKind::InvalidData.into()),
                Ok(n) => self.pending.extend_from_slice(&buf[..n]),
                Err(Errno::INTR) => {}
                Err(Errno::AGAIN) if wait(&self.fd, PollFlags::IN, until)? => {}
                Err(Errno::AGAIN) => return Ok(None),
                Err(err) => return Err(err.into()),
            }
        }
    }
}
