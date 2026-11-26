// tcu Windows driver: serves `DesktopWindows.<command>` requests over the driver named pipe.
// Platform-independent pieces (framing, chords, the element field list) build and test on any OS; the rest is win/.
#![cfg_attr(not(windows), allow(dead_code))]
mod keys;
mod rpc;
mod tree;
#[cfg(windows)]
mod win;

fn main() {
    if std::env::args().any(|a| a == "--version") {
        println!("tcu-windows-driver {} ({})", env!("CARGO_PKG_VERSION"), rpc::API_VERSION);
        return;
    }
    #[cfg(windows)]
    win::main();
    #[cfg(not(windows))]
    {
        eprintln!("tcu-windows-driver: this driver only runs on Windows.");
        std::process::exit(1);
    }
}
