//! Cursor Agent creates .running/<pid> beside its launcher while executing.
//! The PID can outlive the process. It grants no authority and is never used
//! to inspect a process, execute code, or remove a file.
use super::Error;
use rustix::fs::{AtFlags, Dir, FileType, Mode, OFlags, Stat, fstat, open, statat};
use rustix::io::Errno;
use std::path::Path;

pub(super) const DIRECTORY: &str = ".running";
// Bound runtime churn independently of the immutable vendor manifest.
const MAX_MARKERS: usize = 4096;

pub(super) fn check(path: &Path) -> Result<(), Error> {
    let invalid = Error::CursorRuntime;
    let flags = OFlags::RDONLY | OFlags::CLOEXEC | OFlags::NOFOLLOW | OFlags::DIRECTORY;
    let dir = match open(path, flags, Mode::empty()) {
        Ok(dir) => dir,
        Err(Errno::NOENT) => return Ok(()),
        Err(_) => return Err(invalid),
    };
    let user = rustix::process::geteuid().as_raw();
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
        check_marker(user, || statat(&dir, name, AtFlags::SYMLINK_NOFOLLOW))?;
    }
    Ok(())
}

fn check_marker(
    user: u32,
    mut lookup: impl FnMut() -> rustix::io::Result<Stat>,
) -> Result<(), Error> {
    // A worker can exit between enumeration and stat. On APFS, even a
    // successful stat can describe an inode already unlinked during lookup.
    // Confirm disappearance or validate a replacement once, through the
    // same directory descriptor. Never retry an unsafe file or hard link.
    for _ in 0..2 {
        let marker = match lookup() {
            Ok(marker) => marker,
            Err(Errno::NOENT) => return Ok(()),
            Err(_) => return Err(Error::CursorRuntime),
        };
        if FileType::from_raw_mode(marker.st_mode) != FileType::RegularFile
            || marker.st_uid != user
            || marker.st_mode & 0o7133 != 0
            || marker.st_size != 0
        {
            return Err(Error::CursorRuntime);
        }
        match marker.st_nlink {
            1 => return Ok(()),
            0 => continue,
            _ => return Err(Error::CursorRuntime),
        }
    }
    Err(Error::CursorRuntime)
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
        let first = fs::File::create(&path).unwrap();
        fs::remove_file(&path).unwrap();
        let user = rustix::process::geteuid().as_raw();
        assert_eq!(fstat(&first).unwrap().st_nlink, 0);
        let recheck = || {
            let mut initial = true;
            check_marker(user, || {
                if std::mem::take(&mut initial) {
                    fstat(&first)
                } else {
                    rustix::fs::lstat(&path)
                }
            })
        };
        recheck().unwrap();
        assert_eq!(
            check_marker(user, || fstat(&first)),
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
