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
    // A SwiftPM integration fixture must never fall through to normal
    // account discovery when given a production binary by mistake.
    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    let args = {
        let mut args = args;
        if let [_, path, _, marker] = args.as_slice()
            && marker == OsStr::new("--require-library-fixture")
            && Path::new(path).file_name() == Some(OsStr::new("Workspace"))
            && let Some(root) = Path::new(path).parent()
            && env::var_os("MULTPLX_LIBRARY_FIXTURE_HOME").as_deref()
                == Some(root.join("user").as_os_str())
        {
            args.pop();
        }
        args
    };
    if let [home, path, transport] = &args[..]
        && home == OsStr::new("--home")
        && transport == OsStr::new("--stdio")
        && Path::new(path).is_absolute()
    {
        return match multplx_host::host::serve(Path::new(path)) {
            Ok(()) => ExitCode::SUCCESS,
            Err(reason) => {
                eprintln!("multplx-host: {reason}");
                ExitCode::from(reason.exit_status())
            }
        };
    }
    eprintln!("usage: multplx-host --home /absolute/path --stdio");
    ExitCode::FAILURE
}
