#[cfg(not(all(target_os = "macos", target_arch = "aarch64")))]
compile_error!("MyPaste targets Apple Silicon macOS only.");

mod bridge;
mod model;
mod store;
