//! Optional, user-paired client for an already running Mac workspace.
//! No access to the host's private transport, state directory or credentials.
use clap::{Args, Subcommand};
use serde_json::{Value, json};
use std::io::{self, BufRead, IsTerminal, Write};
use std::time::{Duration, Instant};

mod pairing;

#[derive(Debug, Args)]
#[command(
    after_help = "In Multplx for Mac, enable CLI access in Settings, paste the temporary code shown in your terminal, and connect. Keep Settings open. Pair only with a command you started. Each change needs separate approval in the app. Supply JSON on stdin, never credentials.\n\nExamples:\n  mx app discover\n  mx app read\n  echo '{\"action\":\"set\",\"revision\":1,\"values\":{\"appearance.theme\":\"black\"}}' | mx app request\n  mx app session"
)]
pub(super) struct Options {
    #[command(subcommand)]
    command: Action,
}

#[derive(Debug, Subcommand)]
enum Action {
    /// List available operations and schemas.
    Discover,
    /// Read effective settings and their revision.
    Read,
    /// Send one application action as a single JSON line on stdin.
    Request,
    /// Send one JSON action per line for up to five minutes. EOF disconnects.
    Session,
}

const MAX_REQUEST: usize = 32 * 1024;

fn request(line: &[u8]) -> Result<Vec<u8>, &'static str> {
    let value: Value = serde_json::from_slice(line).map_err(|_| "Expected a JSON object.")?;
    match value.get("action").and_then(Value::as_str) {
        Some(
            "read" | "discover" | "inspect" | "preview" | "validate" | "invoke" | "set" | "reset"
            | "undo",
        ) => Ok(value.to_string().into_bytes()),
        _ => Err("Unsupported action. Use mx app discover for available actions."),
    }
}

fn input<R: BufRead>(
    reader: impl FnOnce() -> R + Send + 'static,
    single: bool,
) -> std::sync::mpsc::Receiver<Result<Vec<u8>, &'static str>> {
    use std::io::Read;
    let (tx, rx) = std::sync::mpsc::sync_channel(0);
    std::thread::spawn(move || {
        let mut stdin = reader();
        loop {
            let mut line = Vec::new();
            match (&mut stdin)
                .take(MAX_REQUEST as u64 + 1)
                .read_until(b'\n', &mut line)
            {
                Ok(0) => return,
                Ok(n) if n <= MAX_REQUEST => {
                    let parsed = request(&line);
                    let last = single || parsed.is_err();
                    if tx.send(parsed).is_err() || last {
                        return;
                    }
                }
                _ => {
                    let _ = tx.send(Err("Failed to read a request of at most 32 KiB."));
                    return;
                }
            }
        }
    });
    rx
}

fn execute(command: Action) -> Result<(), &'static str> {
    if !cfg!(target_os = "macos") {
        return Err("This command needs Multplx for Mac on the same computer.");
    }
    if !io::stderr().is_terminal() {
        return Err("Use an interactive terminal for the one-time pairing code.");
    }
    let channel = pairing::pair()?;
    session(
        command,
        channel,
        || io::stdin().lock(),
        io::stdout().lock(),
        Instant::now() + Duration::from_secs(300),
    )
}

fn session<R: BufRead>(
    command: Action,
    mut channel: pairing::Channel,
    reader: impl FnOnce() -> R + Send + 'static,
    mut stdout: impl Write,
    end: Instant,
) -> Result<(), &'static str> {
    let mut failed = false;
    let lines = matches!(command, Action::Request | Action::Session)
        .then(|| input(reader, matches!(command, Action::Request)));
    loop {
        let body = match &lines {
            None => {
                let action = if matches!(command, Action::Read) {
                    "read"
                } else {
                    "discover"
                };
                json!({"action": action}).to_string().into_bytes()
            }
            Some(lines) => loop {
                if channel.closed(end) {
                    return Err("Session ended.");
                }
                let remaining = end.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    return Err("Session ended.");
                }
                use std::sync::mpsc::RecvTimeoutError::*;
                match lines.recv_timeout(remaining.min(Duration::from_millis(200))) {
                    Ok(Ok(_)) if Instant::now() >= end => return Err("Session ended."),
                    Ok(Ok(line)) => break line,
                    Ok(Err(error)) => return Err(error),
                    Err(Timeout) => continue,
                    Err(Disconnected) if matches!(command, Action::Session) => {
                        return if failed {
                            Err("One or more actions failed.")
                        } else {
                            Ok(())
                        };
                    }
                    Err(Disconnected) => return Err("Expected a JSON action on stdin."),
                }
            },
        };
        let reply = channel
            .exchange(&body, end)
            .map_err(|_| "Connection lost. Check the app before trying again.")?;
        writeln!(stdout, "{reply}")
            .and_then(|_| stdout.flush())
            .map_err(|_| "Cannot write the response.")?;
        if reply.get("error").is_some() {
            if !matches!(command, Action::Session) {
                return Err("Action rejected by Multplx.");
            }
            failed = true;
        }
        if !matches!(command, Action::Session) {
            return Ok(());
        }
    }
}

pub(super) fn run(options: Options) -> i32 {
    match execute(options.command) {
        Ok(()) => 0,
        Err(message) => {
            eprintln!("mx app: {message}");
            1
        }
    }
}

#[cfg(test)]
mod tests;
