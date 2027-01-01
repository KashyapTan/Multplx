//! Pin the reviewed executable, explicit entry script, arguments and directory.
//! Package resolution and wrapper execution only happen after approval.
use sha2::{Digest, Sha256};
use std::fs::{self, OpenOptions};
use std::io::Read;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::time::{Duration, Instant};

pub(super) const PATH: &str = "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin";
const UNSAFE: &str = "Choose an installed executable or script without shared write access.";
const WRAPPER: &str = "Use a native MCP executable or a script with an installed interpreter. Replace inline shell code with a script file.";
const ARG: &str = "Use literal arguments and a script path. Set cwd for relative scripts and remove shell expressions or inline credentials.";
const CWD: &str = "Set cwd to an existing working directory owned by you or the system without shared write access.";
const MAX_BYTES: u64 = 256 * 1024 * 1024;

fn filename(path: &str) -> Result<&str, String> {
    Path::new(path)
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| UNSAFE.into())
}

fn executable(path: &Path) -> bool {
    fs::metadata(path).is_ok_and(|m| m.is_file() && m.mode() & 0o111 != 0)
}

pub(crate) fn resolve(command: &str) -> Result<String, String> {
    if command.is_empty() || command.len() > 1024 || command.contains(char::is_control) {
        return Err(UNSAFE.into());
    }
    reject_launcher(filename(command)?)?;
    let path = if Path::new(command).is_absolute() {
        Path::new(command).to_owned()
    } else if !command.starts_with(['.', '-']) && !command.contains('/') {
        std::env::split_paths(PATH)
            .map(|dir| dir.join(command))
            .find(|p| executable(p))
            .ok_or(UNSAFE)?
    } else {
        return Err(UNSAFE.into());
    };
    let target = path.canonicalize().map_err(|_| UNSAFE)?;
    let name = target.to_str().ok_or(UNSAFE)?;
    if !executable(&target) || name.len() > 1024 || name.contains(char::is_control) {
        return Err(UNSAFE.into());
    }
    let resolved = filename(name)?;
    reject_launcher(resolved)?;
    let alias = filename(command)?;
    // Some launchers select their operation from argv[0]. Python also uses
    // the invoked pathname to locate pyvenv.cfg next to a virtual environment.
    if path != target
        && (matches!((alias, resolved), ("uvx", "uv") | ("bunx", "bun"))
            || (alias.starts_with("python")
                && resolved.starts_with("python")
                && venv_config(&path).is_some()))
    {
        return path
            .into_os_string()
            .into_string()
            .map_err(|_| UNSAFE.into());
    }
    Ok(name.into())
}

fn venv_config(program: &Path) -> Option<std::path::PathBuf> {
    let config = program.parent()?.parent()?.join("pyvenv.cfg");
    config.is_file().then_some(config)
}

fn reject_launcher(name: &str) -> Result<(), String> {
    match name {
        "env" | "xargs" | "sudo" | "osascript" | "open" | "su" | "eval" => Err(WRAPPER.into()),
        _ => Ok(()),
    }
}

fn interpreter(name: &str) -> bool {
    matches!(
        name,
        "node"
            | "nodejs"
            | "sh"
            | "dash"
            | "zsh"
            | "bash"
            | "fish"
            | "ksh"
            | "csh"
            | "ruby"
            | "perl"
            | "lua"
            | "php"
    ) || name
        .strip_prefix("python")
        .is_some_and(|v| v.bytes().all(|b| b.is_ascii_digit() || b == b'.'))
}

pub(crate) fn working_directory(dir: &str) -> Result<String, String> {
    if !Path::new(dir).is_absolute() || dir.len() > 1024 || dir.contains(char::is_control) {
        return Err(CWD.into());
    }
    let path = Path::new(dir).canonicalize().map_err(|_| CWD)?;
    let meta = path.metadata().map_err(|_| CWD)?;
    if !meta.is_dir()
        || meta.mode() & 0o022 != 0
        || (meta.uid() != 0 && meta.uid() != rustix::process::getuid().as_raw())
    {
        return Err(CWD.into());
    }
    path.into_os_string().into_string().map_err(|_| CWD.into())
}

struct Image {
    path: std::path::PathBuf,
    alias: Option<std::path::PathBuf>,
    meta: fs::Metadata,
}

impl Image {
    fn current(&self) -> bool {
        if let Some(alias) = &self.alias
            && !fs::metadata(alias)
                .is_ok_and(|m| m.dev() == self.meta.dev() && m.ino() == self.meta.ino())
        {
            return false;
        }
        fs::symlink_metadata(&self.path).is_ok_and(|m| {
            m.dev() == self.meta.dev()
                && m.ino() == self.meta.ino()
                && if self.meta.is_dir() {
                    m.is_dir() && m.uid() == self.meta.uid() && m.mode() == self.meta.mode()
                } else {
                    m.is_file()
                        && m.ctime() == self.meta.ctime()
                        && m.ctime_nsec() == self.meta.ctime_nsec()
                        && m.len() == self.meta.len()
                }
        })
    }
}

struct Pin {
    hash: Sha256,
    images: Vec<Image>,
    until: Instant,
    left: u64,
}

impl Pin {
    fn program(&mut self, command: &str) -> Result<Vec<u8>, String> {
        let resolved = Path::new(command).canonicalize().map_err(|_| UNSAFE)?;
        let target = resolved.to_str().ok_or(UNSAFE)?;
        if filename(command)?.starts_with("python")
            && let Some(config) = venv_config(Path::new(command))
        {
            self.file(config.to_str().ok_or(UNSAFE)?, false)?;
        }
        let head = self.file(target, true)?;
        if command != target {
            self.hash.update(command.as_bytes());
            self.images.last_mut().ok_or(UNSAFE)?.alias = Some(command.into());
        }
        Ok(head)
    }

    // Return the first bytes for shebang checks without retaining the image.
    fn file(&mut self, path: &str, command: bool) -> Result<Vec<u8>, String> {
        let path = Path::new(path);
        if !path.is_absolute() || !path.symlink_metadata().is_ok_and(|m| m.is_file()) {
            return Err(UNSAFE.into());
        }
        let flags = rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK;
        let mut file = OpenOptions::new()
            .read(true)
            .custom_flags(flags.bits() as i32)
            .open(path)
            .map_err(|_| UNSAFE)?;
        let meta = file.metadata().map_err(|_| UNSAFE)?;
        if !meta.is_file()
            || meta.len() == 0
            || meta.len() > self.left
            || meta.mode() & 0o022 != 0
            || (command && meta.mode() & 0o111 == 0)
            || (meta.uid() != 0
                && (meta.nlink() != 1 || meta.uid() != rustix::process::getuid().as_raw()))
        {
            return Err(UNSAFE.into());
        }
        self.left -= meta.len();
        self.hash.update(path.as_os_str().as_encoded_bytes());
        self.hash.update([0]);
        self.hash.update(meta.len().to_le_bytes());
        let mut buf = [0; 32768];
        let mut head = Vec::new();
        let mut left = meta.len();
        while left != 0 {
            if Instant::now() >= self.until {
                return Err("MCP executable verification timed out.".into());
            }
            let n = left.min(buf.len() as u64) as usize;
            file.read_exact(&mut buf[..n]).map_err(|_| UNSAFE)?;
            if head.is_empty() {
                head.extend_from_slice(&buf[..n.min(512)]);
            }
            self.hash.update(&buf[..n]);
            left -= n as u64;
        }
        // Some system launch APIs fall back to a shell on ENOEXEC.
        // Admit only explicit reviewed shebangs and native binary images.
        if command
            && !head.starts_with(b"#!")
            && !matches!(
                head.get(..4),
                Some(
                    b"\x7fELF"
                        | b"\xca\xfe\xba\xbe"
                        | b"\xca\xfe\xba\xbf"
                        | b"\xcf\xfa\xed\xfe"
                        | b"\xfe\xed\xfa\xcf"
                        | b"\xce\xfa\xed\xfe"
                        | b"\xfe\xed\xfa\xce"
                )
            )
        {
            return Err(WRAPPER.into());
        }
        let image = Image {
            path: path.into(),
            alias: None,
            meta,
        };
        if !image.current() {
            return Err(UNSAFE.into());
        }
        self.images.push(image);
        Ok(head)
    }
}

fn shebang(head: &[u8]) -> Result<String, String> {
    let line = std::str::from_utf8(&head[2..head.iter().position(|b| *b == b'\n').ok_or(WRAPPER)?])
        .map_err(|_| WRAPPER)?;
    let words: Vec<_> = line.split_ascii_whitespace().collect();
    let program = match words.as_slice() {
        ["/usr/bin/env", program] => *program,
        [program] if program.starts_with('/') => *program,
        _ => return Err(WRAPPER.into()),
    };
    let program = resolve(program)?;
    if !interpreter(filename(&program)?) {
        return Err(WRAPPER.into());
    }
    Ok(program)
}

pub(super) struct Launch {
    pub program: String,
    pub args: Vec<String>,
    pub digest: String,
    pub cwd: Option<String>,
    images: Vec<Image>,
}

impl Launch {
    pub fn verify(&self) -> Result<(), String> {
        if !self.images.iter().all(Image::current) {
            return Err("The MCP program changed during launch. Review it again.".into());
        }
        Ok(())
    }
}

pub(super) fn launch_at(
    command: &str,
    args: &[String],
    cwd: Option<&str>,
) -> Result<Launch, String> {
    if resolve(command)? != command || args.len() > 64 {
        return Err(UNSAFE.into());
    }
    let mut pin = Pin {
        hash: Sha256::new(),
        images: vec![],
        left: MAX_BYTES,
        until: Instant::now() + Duration::from_secs(5),
    };
    pin.hash.update(serde_json::to_vec(args).map_err(|_| ARG)?);
    if let Some(dir) = cwd {
        if working_directory(dir)? != dir {
            return Err(CWD.into());
        }
        let meta = fs::symlink_metadata(dir).map_err(|_| CWD)?;
        pin.hash.update(b"cwd\0");
        pin.hash.update(dir.as_bytes());
        pin.hash.update(meta.dev().to_le_bytes());
        pin.hash.update(meta.ino().to_le_bytes());
        pin.images.push(Image {
            path: dir.into(),
            alias: None,
            meta,
        });
    }
    let head = pin.program(command)?;
    let mut argv = args.to_vec();
    let mut program = command.to_owned();
    for arg in args {
        // All accepted arguments are passed as individual argv elements.
        if arg.is_empty()
            || arg.len() > 2048
            || arg.contains(char::is_control)
            || arg.contains(['$', '`', ';', '|', '&', '>', '<', '\\'])
            || arg.split(['=', '/']).any(|s| s == "..")
            || (arg.starts_with('@')
                && !arg[1..].split_once('/').is_some_and(|(scope, package)| {
                    multplx_core::mcp::visible(scope) && !package.is_empty()
                }))
        {
            return Err(ARG.into());
        }
    }
    if head.starts_with(b"#!") {
        program = shebang(&head)?;
        if pin.program(&program)?.starts_with(b"#!") {
            return Err(WRAPPER.into());
        }
        argv.insert(0, command.into());
    } else if interpreter(filename(command)?) {
        // Interpret only known switches before a local script. Never convert
        // a command string into a shell invocation.
        let name = filename(command)?;
        let mut rest = args;
        while let Some((flag, others)) = rest.split_first() {
            if (name.starts_with("python") && matches!(flag.as_str(), "-u" | "-B" | "-I" | "-E"))
                || (matches!(name, "node" | "nodejs")
                    && matches!(flag.as_str(), "--no-warnings" | "--enable-source-maps"))
                || (matches!(name, "sh" | "dash" | "zsh" | "bash")
                    && matches!(flag.as_str(), "-e" | "-u" | "-eu"))
            {
                rest = others;
            } else {
                break;
            }
        }
        let script = rest.first().ok_or(WRAPPER)?;
        if name.starts_with("python") && script == "-m" {
            let module = rest.get(1).ok_or(WRAPPER)?;
            if !module.split('.').all(|part| {
                !part.is_empty() && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
            }) {
                return Err(WRAPPER.into());
            }
        } else {
            if name.starts_with("python") && script.starts_with('-') && script != "-c" {
                return Err("Unsupported Python option. Use a script path with only -u, -B, -I or -E as separate flags.".into());
            }
            if script.starts_with('-') || script.len() > 1024 {
                return Err(WRAPPER.into());
            }
            let path = match cwd {
                Some(dir) => Path::new(dir).join(script),
                None => script.into(),
            };
            pin.file(path.to_str().ok_or(WRAPPER)?, false)?;
        }
    }
    Ok(Launch {
        cwd: cwd.map(String::from),
        program,
        args: argv,
        images: pin.images,
        digest: format!("{:x}", pin.hash.finalize()),
    })
}

pub(crate) fn stdio_digest_at(
    command: &str,
    args: &[String],
    cwd: Option<&str>,
) -> Result<String, String> {
    Ok(launch_at(command, args, cwd)?.digest)
}

#[cfg(test)]
pub(super) fn launch(command: &str, args: &[String]) -> Result<Launch, String> {
    launch_at(command, args, None)
}

#[cfg(test)]
pub(super) fn stdio_digest(command: &str, args: &[String]) -> Result<String, String> {
    stdio_digest_at(command, args, None)
}
