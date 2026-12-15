use std::{env, ffi::OsStr, path::Path, process::ExitCode};

fn main() -> ExitCode {
    let args: Vec<_> = env::args_os().skip(1).collect();
    if args.as_slice() == [OsStr::new("--execution-guard")] {
        return multplx_host::owner::guard_main();
    }
    if args.as_slice() == [OsStr::new("--cursor-mcp")] {
        return multplx_host::providers::cursor_bridge::stdio_main();
    }
    if let [mode, path] = &args[..]
        && mode == OsStr::new("--inspect-legacy")
        && Path::new(path).is_absolute()
    {
        let result = multplx_host::migration::inspect(Path::new(path)).and_then(|report| {
            serde_json::to_string(&report)
                .map_err(|_| "Unable to encode recovery report.".to_owned())
        });
        return match result {
            Ok(value) => {
                println!("{value}");
                ExitCode::SUCCESS
            }
            Err(reason) => {
                eprintln!("multplx-host: {reason}");
                ExitCode::FAILURE
            }
        };
    }
    if let [home, path, transport] = &args[..]
        && home == OsStr::new("--home")
        && transport == OsStr::new("--stdio")
        && Path::new(path).is_absolute()
    {
        return match multplx_host::host::serve(Path::new(path)) {
            Ok(()) => ExitCode::SUCCESS,
            Err(reason) => {
                eprintln!("multplx-host: {reason}");
                ExitCode::FAILURE
            }
        };
    }
    eprintln!("usage: multplx-host --home /absolute/path --stdio");
    ExitCode::FAILURE
}
