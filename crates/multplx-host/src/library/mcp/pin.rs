//! Review exactly the executable and script we will run. Never invoke a shell,
//! package resolver or a profile's PATH to discover or install a command.
use sha2::{Digest, Sha256};
use std::fs::{self, OpenOptions};
use std::io::Read;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::time::{Duration, Instant};

pub(super) const PATH: &str = "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin";
const UNSAFE: &str = "Choose an installed executable or script without shared write access.";
const WRAPPER: &str = "Use the installed MCP executable or an absolute Node or Python script. Package launchers, shells and inline code cannot be pinned.";
const ARG: &str = "Use short public flags and an absolute installed script path. Relative files, expansions and command strings are unsupported.";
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
    reject_launcher(filename(name)?)?;
    Ok(name.into())
}

fn reject_launcher(name: &str) -> Result<(), String> {
    match name {
        "env" | "sh" | "dash" | "zsh" | "bash" | "fish" | "ksh" | "csh" | "xargs" | "uv"
        | "uvx" | "bun" | "bunx" | "deno" | "npm" | "npm-cli.js" | "npx" | "npx-cli.js"
        | "pnpm" | "yarn" | "pip" | "pipx" | "poetry" | "docker" | "sudo" | "osascript"
        | "open" | "ruby" | "perl" | "lua" | "swift" | "java" | "php" | "go" | "cargo" => {
            Err(WRAPPER.into())
        }
        _ => Ok(()),
    }
}

fn interpreter(name: &str) -> bool {
    matches!(name, "node" | "nodejs")
        || name
            .strip_prefix("python")
            .is_some_and(|v| v.bytes().all(|b| b.is_ascii_digit() || b == b'.'))
}

struct Image {
    path: std::path::PathBuf,
    meta: fs::Metadata,
}

impl Image {
    fn current(&self) -> bool {
        fs::symlink_metadata(&self.path).is_ok_and(|m| {
            m.is_file()
                && m.dev() == self.meta.dev()
                && m.ino() == self.meta.ino()
                && m.ctime() == self.meta.ctime()
                && m.ctime_nsec() == self.meta.ctime_nsec()
                && m.len() == self.meta.len()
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

pub(super) fn launch(command: &str, args: &[String]) -> Result<Launch, String> {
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
    let head = pin.file(command, true)?;
    let mut argv = args.to_vec();
    let mut program = command.to_owned();
    let mut rest = args;
    if head.starts_with(b"#!") {
        program = shebang(&head)?;
        if pin.file(&program, true)?.starts_with(b"#!") {
            return Err(WRAPPER.into());
        }
        argv.insert(0, command.into());
    } else if interpreter(filename(command)?) {
        // Only switches with well-defined, local semantics may precede the
        // entry point. In particular never accept -c/-m, eval, imports or
        // injected runtime options.
        let python = filename(command)?.starts_with("python");
        while let Some((flag, others)) = rest.split_first() {
            if (python && matches!(flag.as_str(), "-u" | "-B" | "-I" | "-E"))
                || (!python && matches!(flag.as_str(), "--no-warnings" | "--enable-source-maps"))
            {
                rest = others;
            } else {
                break;
            }
        }
        let (script, other) = rest.split_first().ok_or(WRAPPER)?;
        if !script.starts_with('/')
            || script.len() > 1024
            || script.contains(char::is_control)
            || !matches!(
                (
                    python,
                    Path::new(script).extension().and_then(|s| s.to_str())
                ),
                (false, Some("js" | "mjs" | "cjs")) | (true, Some("py"))
            )
        {
            return Err(WRAPPER.into());
        }
        pin.file(script, false)?;
        rest = other;
    }
    // No absolute or relative secondary files, interpreter switches before a
    // script, response files or option values hiding paths or credentials.
    for arg in rest {
        if arg.is_empty()
            || arg.len() > 64
            || !arg
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'='))
            || !(arg.starts_with('-')
                || matches!(arg.as_str(), "stdio" | "serve" | "mcp" | "server")
                || arg.parse::<u32>().is_ok())
        {
            return Err(ARG.into());
        }
    }
    Ok(Launch {
        program,
        args: argv,
        images: pin.images,
        digest: format!("{:x}", pin.hash.finalize()),
    })
}

pub(crate) fn stdio_digest(command: &str, args: &[String]) -> Result<String, String> {
    Ok(launch(command, args)?.digest)
}
