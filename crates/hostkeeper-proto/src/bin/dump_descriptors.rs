//! `dump_descriptors --out FILE`: see [`hostkeeper_proto::dump`]. This file only forwards to it.

fn main() -> std::process::ExitCode {
    hostkeeper_proto::dump::main()
}
