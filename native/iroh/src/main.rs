#[cfg(target_family = "wasm")]
fn main() {}

#[cfg(not(target_family = "wasm"))]
mod companion;

#[cfg(not(target_family = "wasm"))]
mod routes;

#[cfg(test)]
mod frame_selectors;

#[cfg(test)]
mod testgen;

#[cfg(not(target_family = "wasm"))]
#[tokio::main]
async fn main() -> std::process::ExitCode {
    let mut args = std::env::args_os().skip(1);
    match args.next().as_deref() {
        Some(mode) if mode == "relay" => return check_relay(args.collect()),
        Some(mode) if mode == "web" => return check_web(args.collect()),
        _ => (),
    }
    match companion::run().await {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("albedo-iroh: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}

/// The refusal status of `albedo-iroh relay` and `albedo-iroh web`, distinct from the status 1 that
/// every other failure exits with, so the daemon can tell a relay this parser
/// refuses from a helper that could not answer.
#[cfg(not(target_family = "wasm"))]
const RELAY_REFUSED: u8 = 65;

/// `albedo-iroh relay <value>` prints the relay as `serve --relay` would use
/// it and exits zero, or exits with `RELAY_REFUSED` when `serve` would refuse
/// it. The daemon asks this before it saves a relay.
#[cfg(not(target_family = "wasm"))]
fn check_relay(args: Vec<std::ffi::OsString>) -> std::process::ExitCode {
    let [value] = args.as_slice() else {
        eprintln!("usage: albedo-iroh relay <HTTPS origin>");
        return std::process::ExitCode::FAILURE;
    };
    match value.to_str().map(albedo_iroh::canonical_relay) {
        Some(Ok(relay)) => {
            println!("{relay}");
            std::process::ExitCode::SUCCESS
        }
        Some(Err(error)) => {
            eprintln!("albedo-iroh: {error}");
            std::process::ExitCode::from(RELAY_REFUSED)
        }
        None => {
            eprintln!("albedo-iroh: the relay is not UTF-8");
            std::process::ExitCode::from(RELAY_REFUSED)
        }
    }
}

/// `albedo-iroh web <value>` exits zero when a browser can open `value` as an
/// invitation's web address, and with `RELAY_REFUSED` when it cannot
/// (`albedo_iroh::check_web_address`). It prints nothing on success. The
/// daemon asks this before it uses a web address.
#[cfg(not(target_family = "wasm"))]
fn check_web(args: Vec<std::ffi::OsString>) -> std::process::ExitCode {
    let [value] = args.as_slice() else {
        eprintln!("usage: albedo-iroh web <URL>");
        return std::process::ExitCode::FAILURE;
    };
    match value.to_str().map(albedo_iroh::check_web_address) {
        Some(Ok(())) => std::process::ExitCode::SUCCESS,
        Some(Err(_)) | None => std::process::ExitCode::from(RELAY_REFUSED),
    }
}
