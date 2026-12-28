//! Deadline-bounded, nonblocking anonymous pipes. The reader owns the
//! incomplete line across timeouts so a slow sender can't splice frames.
mod spool;
pub(crate) use spool::Frame;
use spool::Spool;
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
    spool: Option<Spool>,
    offset: usize,
    limit: usize,
}

impl<F: AsFd> Lines<F> {
    pub(crate) fn new(fd: F, limit: usize) -> io::Result<Self> {
        nonblocking(&fd)?;
        Ok(Self {
            fd,
            pending: vec![],
            spool: None,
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
        self.spool = None;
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
        self.next_frame(until, limit)
            .map(|frame| frame.map(Frame::into_bytes))
    }

    pub(super) fn next_frame(&mut self, until: Instant, limit: usize) -> io::Result<Option<Frame>> {
        let mut buf = [0; 8192];
        let mut scanned = self.offset;
        loop {
            let spooled = self.spool.as_ref().map_or(0, Spool::len);
            if let Some(pos) = self.pending[scanned..].iter().position(|b| *b == b'\n') {
                let end = scanned + pos;
                if spooled + (end - self.offset) > limit {
                    return Err(ErrorKind::FileTooLarge.into());
                }
                let tail = &self.pending[self.offset..end];
                let line = if let Some(mut spool) = self.spool.take() {
                    spool.append(tail)?;
                    spool.finish()?
                } else {
                    Frame::inline(tail.to_vec())
                };
                self.offset = end + 1;
                return Ok(Some(line));
            }
            if self.offset != 0 {
                self.pending.drain(..self.offset);
                self.offset = 0;
            }
            scanned = self.pending.len();
            if spooled + scanned > limit {
                return Err(ErrorKind::FileTooLarge.into());
            }
            if scanned > MAX || (self.spool.is_some() && scanned >= 64 * 1024) {
                self.spool
                    .get_or_insert_with(Spool::new)
                    .append(&self.pending)?;
                if self.pending.capacity() > MAX {
                    self.pending = Vec::with_capacity(64 * 1024);
                } else {
                    self.pending.clear();
                }
                scanned = 0;
                // Keep interrupts and other controls responsive even if a
                // producer can fill the pipe faster than we can drain it.
                if Instant::now() >= until {
                    return Ok(None);
                }
            }
            match read(&self.fd, &mut buf) {
                Ok(0) if scanned == 0 && self.spool.is_none() => {
                    return Err(ErrorKind::UnexpectedEof.into());
                }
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::time::Duration;

    #[test]
    fn spill_survives_empty_polls_and_returns_only_one_line() {
        let (input, mut output) = io::pipe().unwrap();
        let mut lines = Lines::new(input, MAX).unwrap();
        let (sent, ready) = std::sync::mpsc::channel();
        let (finish, resume) = std::sync::mpsc::channel();
        let writer = std::thread::spawn(move || {
            output.write_all(&vec![b'x'; MAX + 1]).unwrap();
            output.write_all(&[0xe2]).unwrap();
            sent.send(()).unwrap();
            resume.recv().unwrap();
            output.write_all(b"\x82\xac\nnext\n").unwrap();
        });
        let end = Instant::now() + Duration::from_secs(10);
        while ready.try_recv().is_err() {
            assert!(Instant::now() < end);
            assert_eq!(
                lines
                    .next_bounded(Instant::now() + Duration::from_millis(5), MAX + 4)
                    .unwrap(),
                None
            );
        }
        assert_eq!(lines.next_bounded(Instant::now(), MAX + 4).unwrap(), None);
        assert!(lines.spool.is_some());
        finish.send(()).unwrap();
        let line = lines.next_bounded(end, MAX + 4).unwrap().unwrap();
        assert_eq!(line.len(), MAX + 4);
        assert_eq!(&line[MAX + 1..], "€".as_bytes());
        assert!(line[..MAX + 1].iter().all(|&b| b == b'x'));
        assert_eq!(lines.next(end).unwrap().unwrap(), b"next");
        writer.join().unwrap();
    }

    #[test]
    fn spilled_prefix_counts_toward_the_cap_and_truncated_lines_are_invalid() {
        for (suffix, expected) in [
            (b"\n".as_slice(), ErrorKind::FileTooLarge),
            (b"".as_slice(), ErrorKind::InvalidData),
        ] {
            let (input, mut output) = io::pipe().unwrap();
            let mut lines = Lines::new(input, MAX).unwrap();
            let writer = std::thread::spawn(move || {
                output.write_all(&vec![b'x'; MAX + 32768]).unwrap();
                output.write_all(suffix).unwrap();
            });
            let cap = MAX + 32768 - suffix.len();
            let end = Instant::now() + Duration::from_secs(5);
            assert_eq!(lines.next_bounded(end, cap).unwrap_err().kind(), expected);
            writer.join().unwrap();
        }
    }
    #[test]
    fn overflow_shutdown_drains_the_unread_suffix_instead_of_charging_the_spill_twice() {
        let (input, mut output) = io::pipe().unwrap();
        let mut lines = Lines::new(input, MAX).unwrap();
        let writer = std::thread::spawn(move || {
            output.write_all(&vec![b'x'; MAX + 256 * 1024]).unwrap();
            output.write_all(b"\ntrailer\n").unwrap();
        });
        let end = Instant::now() + Duration::from_secs(10);
        assert_eq!(
            lines
                .next_bounded(end, MAX + 128 * 1024)
                .unwrap_err()
                .kind(),
            ErrorKind::FileTooLarge
        );
        let mut remaining = 256 * 1024;
        lines.discard_until(end, &mut remaining).unwrap();
        assert!(lines.spool.is_none());
        assert_eq!(
            lines.next(end).unwrap_err().kind(),
            ErrorKind::UnexpectedEof
        );
        writer.join().unwrap();
    }
}
