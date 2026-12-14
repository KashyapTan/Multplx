//! Compatibility adapter for the shared aggregate usage reader.
use clap::Parser;
use multplx_core::usage::{cursor_export, report};
use std::{ffi::OsString, path::PathBuf};
use time::OffsetDateTime;
#[derive(Parser)]
#[command(
    name = "mx usage",
    bin_name = "mx usage",
    about = "Summarize local provider history by UTC day",
    long_about = "Summarize local provider history by UTC day, including the current day.
Reads Codex, Claude Code and Pi session records, plus an optional Cursor
dashboard export at ~/.cursor/usage.csv. No sign-in, network or writes.
Limits are the latest recorded snapshot. Local history may span accounts.
Dollar values are reported usage or standard API equivalents, not invoices.
See docs/workspace-entry.md#provider-usage for sources and limitations."
)]
struct Options {
    /// Number of UTC days to include (1-365).
    #[arg(long, default_value="30", value_parser=clap::value_parser!(u16).range(1..=365))]
    days: u16,
    /// Emit the aggregate report as JSON.
    #[arg(long)]
    json: bool,
    /// Read only the export selected via MX_USAGE_CURSOR_CSV (absolute path).
    #[arg(long)]
    cursor_only: bool,
}

pub(crate) fn run(args: &[OsString]) -> i32 {
    run_with(args, |key| std::env::var_os(key).map(PathBuf::from))
}

fn run_with(args: &[OsString], path: impl Fn(&str) -> Option<PathBuf>) -> i32 {
    let opts = match Options::try_parse_from(std::iter::once(&OsString::from("usage")).chain(args))
    {
        Ok(opts) => opts,
        Err(e) => {
            let _ = e.print();
            return e.exit_code();
        }
    };
    let Some(home) = path("HOME").filter(|p| p.is_absolute()) else {
        eprintln!("usage requires an absolute HOME");
        return 1;
    };
    let now = OffsetDateTime::now_utc();
    let report = if opts.cursor_only {
        let Some(report) =
            path("MX_USAGE_CURSOR_CSV").and_then(|file| cursor_export(opts.days, now, &file).ok())
        else {
            eprintln!("Choose a readable Cursor usage CSV with dated token rows, up to 16 MiB.");
            return 1;
        };
        report
    } else {
        report(opts.days, now, |name, default| {
            path(name)
                .filter(|p| p.is_absolute())
                .unwrap_or_else(|| home.join(default))
        })
    };
    if opts.json {
        println!(
            "{}",
            serde_json::to_string(&report).expect("aggregate JSON")
        );
    } else {
        println!("{}", report.text());
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};
    use tempfile::tempdir;
    #[test]
    fn arguments() {
        assert_eq!(run(&["--help".into()]), 0);
        for d in ["0", "366", "-2", "x"] {
            assert_eq!(run(&["--days".into(), d.into()]), 2);
        }
        let opts = Options::try_parse_from(["usage", "--days", "90", "--json"]).unwrap();
        assert_eq!(opts.days, 90);
        assert!(opts.json);
    }

    #[test]
    fn cli_uses_only_its_configured_sources() {
        let tmp = tempdir().unwrap();
        let home = tmp.path();
        fs::create_dir_all(home.join("custom/sessions")).unwrap();
        fs::write(
            home.join("custom/sessions/live.jsonl"),
            r#"{"type":"turn_context","payload":{"model":"gpt-6.3-astra"}}"#,
        )
        .unwrap();
        let configured = |key: &str| match key {
            "HOME" => Some(home.to_owned()),
            "CODEX_HOME" => Some(home.join("custom")),
            _ => None,
        };
        assert_eq!(run_with(&["--json".into()], configured), 0);
        assert_eq!(run_with(&[], configured), 0);
        assert_eq!(run_with(&[], |_| None), 1);
    }

    #[test]
    fn selected_cursor_csv_is_read_once_in_isolation_and_never_copied() {
        let tmp = tempdir().unwrap();
        let home = tmp.path();
        let file = home.join("Private name.CSV");
        let command = || {
            run_with(
                &["--cursor-only".into(), "--json".into()],
                |name| match name {
                    "HOME" => Some(home.to_owned()),
                    "MX_USAGE_CURSOR_CSV" => Some(file.clone()),
                    _ => panic!("unrelated provider read"),
                },
            )
        };
        assert_eq!(command(), 1);
        fs::write(&file, "Date,Model\n2025-01-01T00:00:00Z,secret").unwrap();
        assert_eq!(command(), 1);
        let data = "Date,Input (w/ Cache Write),Input (w/o Cache Write),Cache Read,Output,Cost\n2025-01-01T00:00:00Z,1,2,3,4,0.01";
        fs::write(&file, data).unwrap();
        assert_eq!(command(), 0);
        assert_eq!(fs::read_to_string(&file).unwrap(), data);
        assert_eq!(fs::read_dir(home).unwrap().count(), 1);
        fs::rename(&file, home.join("original.csv")).unwrap();
        symlink(home.join("original.csv"), &file).unwrap();
        assert_eq!(command(), 1);
        assert_eq!(
            run_with(&["--cursor-only".into()], |name| if name == "HOME" {
                Some(home.to_owned())
            } else {
                Some("relative.csv".into())
            }),
            1
        );
    }
}
