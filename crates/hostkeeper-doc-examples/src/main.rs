//! `hostkeeper-doc-examples FILE...`: forwards to [`hostkeeper_doc_examples::run`].

use std::path::PathBuf;
use std::process::ExitCode;

fn main() -> ExitCode {
    let files: Vec<PathBuf> = std::env::args_os().skip(1).map(PathBuf::from).collect();
    ExitCode::from(hostkeeper_doc_examples::run(&files, &mut std::io::stderr()))
}
