//! Cursor's ACP startup runs its LOGIN check before initialize. A stored
//! API key can make that check clear *all* credentials. Neither token flags
//! nor a successful status lookup rules out a mixed store. Query presence
//! only, at the driver boundary immediately before each vendor child.
use super::*;

pub(in crate::providers::cursor) fn fixture(c: &Config) -> bool {
    cfg!(all(feature = "host-fixtures", debug_assertions))
        && option_env!("MULTPLX_TEST_CURSOR_NODE_SHA256") == Some(c.launch_sha256())
}

pub(crate) fn check_credentials(c: &Config, cmd: &std::process::Command) -> Result<(), Error> {
    if c.provider != "cursor" || c.existing_native.is_none() {
        return Ok(());
    }
    check_workspace(c)?;
    let home = c.native_home.as_deref().ok_or(Error::Policy)?;
    let file = home.join(".cursor/auth.json");
    let store = cmd
        .get_envs()
        .find_map(|(name, value)| (name == "AGENT_CLI_CREDENTIAL_STORE").then_some(value))
        .flatten();
    if fixture(c) && store.is_some_and(|s| s == "file") {
        return match file.symlink_metadata() {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            _ => Err(Error::CursorCredential),
        };
    }
    #[cfg(all(target_os = "macos", not(test)))]
    {
        // Match the macOS CLI's selected store, independent of its settings
        // directory. Never fall back between Keychain and file credentials.
        match store {
            Some(v) if v == "file" => return file_store(&file),
            Some(v) if v == "default" => (),
            None => (),
            _ => return Err(Error::CursorCredential),
        }
        // errSecItemNotFound (-25300 modulo 256). No -g/-w flags. The
        // service and account match Cursor Agent's macOS credential manager.
        keychain_store(|args| metadata_query("/usr/bin/security", args, None))
    }
    #[cfg(any(not(target_os = "macos"), test))]
    Err(Error::CursorCredential)
}

#[cfg(any(target_os = "macos", test))]
fn keychain_store(query: impl FnOnce(&[&str]) -> Result<i32, Error>) -> Result<(), Error> {
    let code = query(&[
        "find-generic-password",
        "-s",
        "cursor-api-key",
        "-a",
        "cursor-user",
    ])?;
    if code == 44 {
        Ok(())
    } else {
        Err(Error::CursorCredential)
    }
}

#[test]
fn keychain_requires_confirmed_absence_without_requesting_password_data() {
    for code in [0, 1, 2, 44, 51] {
        let result = keychain_store(|args| {
            assert_eq!(
                args,
                [
                    "find-generic-password",
                    "-s",
                    "cursor-api-key",
                    "-a",
                    "cursor-user"
                ]
            );
            Ok(code)
        });
        assert_eq!(result.is_ok(), code == 44);
    }
    assert_eq!(
        keychain_store(|_| Err(Error::CursorCredential)),
        Err(Error::CursorCredential)
    );
}

#[cfg(target_os = "macos")]
fn metadata_query(tool: &str, args: &[&str], input: Option<std::fs::File>) -> Result<i32, Error> {
    use std::{
        process::{Command, Stdio},
        time::{Duration, Instant},
    };
    let mut child = Command::new(tool)
        .args(args)
        .env_clear()
        .current_dir("/")
        .stdin(input.map_or_else(Stdio::null, Stdio::from))
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| Error::CursorCredential)?;
    let deadline = Instant::now() + Duration::from_secs(3);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.code().ok_or(Error::CursorCredential),
            Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(5)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(Error::CursorCredential);
            }
        }
    }
}

#[cfg(target_os = "macos")]
fn file_store(path: &Path) -> Result<(), Error> {
    use rustix::fs::{Mode, OFlags, open};
    use std::{fs::File, io::Seek, os::unix::fs::MetadataExt};
    let invalid = Error::CursorCredential;
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    let mut file = match open(path, flags, Mode::empty()) {
        Ok(fd) => File::from(fd),
        Err(rustix::io::Errno::NOENT) => return Ok(()),
        _ => return Err(invalid),
    };
    let meta = file.metadata().map_err(|_| invalid)?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.len() > 1024 * 1024
        || meta.uid() != nix::unistd::Uid::effective().as_raw()
    {
        return Err(invalid);
    }
    // Supply a descriptor, never an extracted value. A malformed file also
    // fails the key query. Require affirmative token type metadata first.
    // plutil -lint parses property lists, not JSON credential files.
    let mut query = |args: &[&str]| {
        file.rewind().map_err(|_| invalid)?;
        metadata_query(
            "/usr/bin/plutil",
            args,
            Some(file.try_clone().map_err(|_| invalid)?),
        )
    };
    if query(&["-type", "accessToken", "-expect", "string", "-"])? != 0
        || query(&["-type", "apiKey", "-"])? != 1
    {
        return Err(invalid);
    }
    let current = path.symlink_metadata().map_err(|_| invalid)?;
    if (
        current.dev(),
        current.ino(),
        current.len(),
        current.modified().ok(),
    ) != (meta.dev(), meta.ino(), meta.len(), meta.modified().ok())
    {
        return Err(invalid);
    }
    Ok(())
}

#[cfg(all(test, target_os = "macos"))]
#[test]
fn file_metadata_check_never_mutates_or_accepts_an_ambiguous_store() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("auth.json");
    assert_eq!(file_store(&path), Ok(()));
    for (data, safe) in [
        (
            r#"{"accessToken":"fixture","refreshToken":"fixture"}"#,
            true,
        ),
        (r#"{"apiKey":"fixture"}"#, false),
        (
            r#"{"apiKey":"fixture","accessToken":"fixture","refreshToken":"fixture"}"#,
            false,
        ),
        ("malformed", false),
    ] {
        std::fs::write(&path, data).unwrap();
        assert_eq!(file_store(&path).is_ok(), safe);
        assert_eq!(std::fs::read_to_string(&path).unwrap(), data);
    }
    let alias = dir.path().join("alias");
    std::os::unix::fs::symlink(&path, &alias).unwrap();
    assert_eq!(file_store(&alias), Err(Error::CursorCredential));
}
