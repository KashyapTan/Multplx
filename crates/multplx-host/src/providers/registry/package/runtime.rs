//! Cursor Agent creates .running/<pid> beside its launcher while executing.
//! The PID can outlive the process. It grants no authority and is never used
//! to inspect a process, execute code, or remove a file.
use super::Error;
use regex::Regex;
use rustix::fd::OwnedFd;
use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags, Stat, fstat, open, openat, statat};
use rustix::io::Errno;
use std::{path::Path, sync::LazyLock};

pub(super) const DIRECTORY: &str = ".running";
// Bound runtime churn independently of the immutable vendor manifest.
const MAX_MARKERS: usize = 4096;
const MAX_BYTES: usize = 512;

// A legacy empty marker or a single basename and separator, optionally
// followed by the C-locale "ps -o lstart=" value. Cursor writes the image
// first and can change its name on the second write. Check only the shape,
// never resolve the image, consult the PID, or use either field for trust.
fn valid_identity(data: &[u8]) -> bool {
    static IDENTITY: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(concat!(
            r"\A[A-Za-z0-9_][A-Za-z0-9_.+-]{0,254}\|",
            r"(?:(?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) ",
            r"(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) ",
            r"(?:[ 0]?[1-9]|[12][0-9]|3[01]) ",
            r"(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9] [0-9]{4})?\z",
        ))
        .unwrap()
    });
    data.is_empty() || std::str::from_utf8(data).is_ok_and(|s| IDENTITY.is_match(s))
}

fn safe_marker(meta: &Stat, user: u32) -> bool {
    FileType::from_raw_mode(meta.st_mode) == FileType::RegularFile
        && meta.st_uid == user
        && meta.st_mode & 0o7133 == 0
        && (0..=MAX_BYTES as i64).contains(&meta.st_size)
        && meta.st_nlink <= 1
}

pub(super) fn check(path: &Path) -> Result<(), Error> {
    check_for_user(path, rustix::process::geteuid().as_raw())
}

fn check_for_user(path: &Path, user: u32) -> Result<(), Error> {
    let invalid = Error::CursorRuntime;
    let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::DIRECTORY;
    let dir = match open(path, flags, Mode::empty()) {
        Ok(dir) => dir,
        Err(Errno::NOENT) => return Ok(()),
        Err(_) => return Err(invalid),
    };
    let meta = fstat(&dir).map_err(|_| invalid)?;
    if meta.st_uid != user || meta.st_mode & 0o7022 != 0 {
        return Err(invalid);
    }
    let mut left = MAX_MARKERS;
    for entry in Dir::read_from(&dir).map_err(|_| invalid)? {
        let entry = entry.map_err(|_| invalid)?;
        let name = entry.file_name();
        if matches!(name.to_bytes(), b"." | b"..") {
            continue;
        }
        left = left.checked_sub(1).ok_or(invalid)?;
        let pid = name.to_str().map_err(|_| invalid)?;
        if !pid.as_bytes().iter().all(u8::is_ascii_digit)
            || pid.starts_with('0')
            || pid.parse::<i32>().is_err()
        {
            return Err(invalid);
        }
        check_marker(user, || {
            // Reject special files before opening. A name may have changed
            // since stat, so also check the descriptor before reading it.
            if !safe_marker(&statat(&dir, name, AtFlags::SYMLINK_NOFOLLOW)?, user) {
                return Err(Errno::INVAL);
            }
            let flags = OFlags::RDONLY
                | OFlags::CLOEXEC
                | OFlags::NOFOLLOW
                | OFlags::NONBLOCK
                | OFlags::NOCTTY;
            openat(&dir, name, flags, Mode::empty())
        })?;
    }
    Ok(())
}

fn check_marker(
    user: u32,
    mut lookup: impl FnMut() -> rustix::io::Result<OwnedFd>,
) -> Result<(), Error> {
    let invalid = Error::CursorRuntime;
    // A worker can exit or replace its marker during lookup or read. Only
    // retry an unlinked inode, never a hard link or unsafe replacement.
    for _ in 0..3 {
        let file = match lookup() {
            Ok(file) => file,
            Err(Errno::NOENT) => return Ok(()),
            Err(_) => return Err(invalid),
        };
        let before = fstat(&file).map_err(|_| invalid)?;
        if !safe_marker(&before, user) {
            return Err(invalid);
        }
        // Use one bounded snapshot. Reading to the previous length or
        // appending a second read could splice two valid identities.
        let mut data = [0; MAX_BYTES + 1];
        let size = rustix::io::pread(&file, &mut data[..], 0).map_err(|_| invalid)?;
        let after = fstat(&file).map_err(|_| invalid)?;
        if !safe_marker(&after, user) || size > MAX_BYTES || !valid_identity(&data[..size]) {
            return Err(invalid);
        }
        if before.st_nlink == 1 && after.st_nlink == 1 {
            return Ok(());
        }
    }
    Err(invalid)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn cursor_unlinked_marker_requires_confirmed_absence_or_a_valid_replacement() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("123");
        let first = fs::File::create_new(&path).unwrap();
        fs::remove_file(&path).unwrap();
        let user = rustix::process::geteuid().as_raw();
        assert_eq!(fstat(&first).unwrap().st_nlink, 0);
        let recheck = || {
            let mut initial = true;
            check_marker(user, || {
                if std::mem::take(&mut initial) {
                    rustix::io::dup(&first)
                } else {
                    open(&path, OFlags::RDONLY | OFlags::NOFOLLOW, Mode::empty())
                }
            })
        };
        recheck().unwrap();
        assert_eq!(
            check_marker(user, || rustix::io::dup(&first)),
            Err(Error::CursorRuntime)
        );
        fs::write(&path, []).unwrap();
        recheck().unwrap();
        fs::write(&path, b"payload").unwrap();
        assert_eq!(recheck(), Err(Error::CursorRuntime));
        fs::remove_file(&path).unwrap();
        first.set_len(1).unwrap();
        assert_eq!(recheck(), Err(Error::CursorRuntime));
    }

    #[test]
    fn cursor_repeated_pid_reuse_still_requires_a_conclusive_lookup() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("123");
        let user = rustix::process::geteuid().as_raw();
        // Keep each superseded inode open, as if the worker exited between
        // openat and fstat. Only a fresh lookup can confirm the current state.
        let superseded = ["node|", "cursor-agent|Thu Jan  1 01:15:25 2026", "other|"].map(|body| {
            fs::write(&path, body).unwrap();
            let file = fs::File::open(&path).unwrap();
            fs::remove_file(&path).unwrap();
            file
        });
        let inspect = |count| {
            let mut files = superseded.iter().take(count);
            check_marker(user, || {
                files.next().map_or_else(
                    || open(&path, OFlags::RDONLY | OFlags::NOFOLLOW, Mode::empty()),
                    rustix::io::dup,
                )
            })
        };
        assert_eq!(inspect(2), Ok(()));
        fs::write(&path, b"node|").unwrap();
        assert_eq!(inspect(2), Ok(()));
        assert_eq!(inspect(3), Err(Error::CursorRuntime));
        fs::write(&path, b"invalid").unwrap();
        assert_eq!(inspect(2), Err(Error::CursorRuntime));
    }

    #[test]
    fn cursor_identity_markers_allow_initialization_and_reject_malformed_contents() {
        let tmp = tempfile::tempdir().unwrap();
        let marker = tmp.path().join("9301");
        for valid in [
            "",
            "node|",
            "cursor-agent|Fri Dec 25 23:05:59 2026",
            "other_agent-2.0|Mon Jun  1 00:00:00 2026",
        ] {
            fs::write(&marker, valid).unwrap();
            check(tmp.path()).unwrap();
            assert_eq!(fs::read(&marker).unwrap(), valid.as_bytes());
        }
        for invalid in [
            &b"|"[..],
            b"node",
            b"node||",
            b"node|invalid",
            b"/tmp/node|",
            b"../agent|",
            b"node|Fri Dec 25 23:05:59 2026|",
            b"node|Fri Dec 25 30:70:80 2026",
            b"node|\n",
            b"node|\x00",
            b"node|\xff",
            b"node|;echo command",
            &[b'x'; MAX_BYTES + 1],
        ] {
            fs::write(&marker, invalid).unwrap();
            assert_eq!(check(tmp.path()), Err(Error::CursorRuntime), "{invalid:?}");
        }
    }

    #[test]
    fn cursor_rejects_a_different_directory_or_marker_owner() {
        let tmp = tempfile::tempdir().unwrap();
        let user = rustix::process::geteuid().as_raw();
        let other = user.wrapping_add(1);
        assert_eq!(check_for_user(tmp.path(), other), Err(Error::CursorRuntime));
        let path = tmp.path().join("41");
        fs::write(&path, b"node|").unwrap();
        let lookup = || open(&path, OFlags::RDONLY | OFlags::NOFOLLOW, Mode::empty());
        assert_eq!(check_marker(other, lookup), Err(Error::CursorRuntime));
        check_marker(user, lookup).unwrap();
    }

    #[test]
    fn cursor_checks_survive_concurrent_creation_updates_replacement_and_exit() {
        let tmp = tempfile::tempdir().unwrap();
        let running = tmp.path().join(DIRECTORY);
        fs::create_dir(&running).unwrap();
        let start = std::sync::Barrier::new(3);
        std::thread::scope(|scope| {
            for worker in 0..2 {
                let running = &running;
                let staged = tmp.path().join(worker.to_string());
                let barrier = &start;
                scope.spawn(move || {
                    barrier.wait();
                    // Each launch owns one PID. Its original and replacement
                    // can both disappear, leaving a third lookup to confirm
                    // absence. Immediate reuse could exhaust that safety bound.
                    for launch in 0..100 {
                        let marker = running.join((1 + 2 * launch + worker).to_string());
                        fs::write(&marker, b"node|").unwrap();
                        fs::write(&marker, b"cursor-agent|Thu Jan  1 01:15:25 2026").unwrap();
                        fs::write(&staged, b"other|").unwrap();
                        fs::rename(&staged, &marker).unwrap();
                        fs::remove_file(&marker).unwrap();
                    }
                });
            }
            start.wait();
            for _ in 0..200 {
                check(&running).unwrap();
            }
        });
        check(&running).unwrap();
    }

    #[test]
    fn cursor_marker_validation_never_follows_links_or_ignores_arbitrary_entries() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        let running = root.join(DIRECTORY);
        let invalid = || assert_eq!(check(&running), Err(Error::CursorRuntime));
        check(&running).unwrap();
        fs::write(&running, []).unwrap();
        invalid();
        fs::remove_file(&running).unwrap();
        let outside = root.join("other");
        fs::create_dir(&outside).unwrap();
        symlink(&outside, &running).unwrap();
        invalid();
        fs::remove_file(&running).unwrap();
        fs::create_dir(&running).unwrap();
        fs::set_permissions(&running, fs::Permissions::from_mode(0o777)).unwrap();
        invalid();
        fs::set_permissions(&running, fs::Permissions::from_mode(0o755)).unwrap();
        check(&running).unwrap();
        for name in ["0", "-8", "+4", "01", "2147483648", "1.js", ".hidden", "９"] {
            let file = running.join(name);
            fs::write(&file, []).unwrap();
            invalid();
            fs::remove_file(file).unwrap();
        }
        let file = running.join("123");
        fs::create_dir(&file).unwrap();
        invalid();
        fs::remove_dir(&file).unwrap();
        // A replacement between the name check and open must be rejected
        // on descriptor type before attempting any read.
        let (socket, _peer) = std::os::unix::net::UnixStream::pair().unwrap();
        assert_eq!(
            check_marker(rustix::process::geteuid().as_raw(), || rustix::io::dup(
                &socket
            )),
            Err(Error::CursorRuntime)
        );
        let other = outside.join("empty");
        fs::write(&other, []).unwrap();
        symlink(&other, &file).unwrap();
        invalid();
        fs::remove_file(&file).unwrap();
        fs::hard_link(other, &file).unwrap();
        invalid();
        fs::remove_file(&file).unwrap();
        fs::write(&file, []).unwrap();
        for mode in [0o700, 0o664, 0o602, 0o4600] {
            fs::set_permissions(&file, fs::Permissions::from_mode(mode)).unwrap();
            invalid();
        }
        for mode in [0o644, 0o600] {
            fs::set_permissions(&file, fs::Permissions::from_mode(mode)).unwrap();
            check(&running).unwrap();
        }
    }
}
