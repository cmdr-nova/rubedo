#[cfg(target_family = "wasm")]
fn main() {}

#[cfg(not(target_family = "wasm"))]
mod companion;

#[cfg(not(target_family = "wasm"))]
mod routes;

#[cfg(test)]
mod testgen;

#[cfg(not(target_family = "wasm"))]
#[tokio::main]
async fn main() -> std::process::ExitCode {
    match companion::run().await {
        Ok(()) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("albedo-iroh: {error}");
            std::process::ExitCode::FAILURE
        }
    }
}
