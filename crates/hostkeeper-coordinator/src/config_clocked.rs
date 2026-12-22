//! The start and the binary on a clock.
//!
//! The coordinator's clock is the time since its start, unless the caller gives one: the
//! binary's `main` gives none, and [`main_with_clock`] is the binary with the clock its caller
//! gives. That is the entry of a test build of the coordinator, whose suite sets the clock to
//! judge what the coordinator decides over time from outside its process; the shipped binary has
//! no flag or file that sets it.

use std::ffi::OsString;
use std::io;
use std::net::SocketAddr;
use std::path::Path;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::Duration;

use clap::Parser;
use hostkeeper_oidc::Roots;
use tokio::io::{AsyncRead, AsyncWrite};

use super::{
    Bound, Cli, Command, DEFAULT_UI_DIR, Serve, StartError, bind_tcp, build_on, config_file,
    run_as, signalled, start_line, stop,
};
use crate::audit_file::wall_clock;
use crate::backup::{backup, finish, restore};
use crate::enrollment::os_random;
use crate::graceful::Graceful;
use crate::health::Serving;
use crate::listen::Remote;
use crate::lock::FileLock;
use crate::service::Clock;
use crate::transfer::export;

/// [`super::start`], on `clock` when there is one.
pub(super) async fn start_on<Bind, Binding, Accept, Next, Stream>(
    flags: Serve,
    roots: Roots,
    bind: Bind,
    stop: impl Future<Output = io::Result<()>>,
    clock: Option<Clock>,
) -> Result<(), StartError>
where
    Bind: Fn(SocketAddr) -> Binding,
    Binding: Future<Output = io::Result<(SocketAddr, Accept)>>,
    Accept: FnMut() -> Next + Send,
    Next: Future<Output = io::Result<Stream>> + Send,
    Stream: AsyncRead + AsyncWrite + Remote + Unpin + Send + 'static,
{
    let parts = build_on(&flags, roots, &FileLock, clock)?;
    let coordinator = Arc::clone(&parts.coordinator);
    let (health, graceful) = (Serving::default(), Graceful::default());
    let print = |bound: Bound| println!("{}", start_line(&bound));
    let serving = run_as(parts, bind, print, health.clone(), graceful.clone());
    let delay = Duration::from_secs(flags.drain_delay_secs);
    stop::stopped(&coordinator, stop, delay, health, &graceful, serving).await
}

/// Builds the runtime and runs the coordinator on it until a signal, serving
/// [`DEFAULT_UI_DIR`] when `--ui-dir` is absent and that path is a directory, on `clock` when
/// there is one.
fn runtime(flags: Serve, clock: Option<Clock>, roots: Roots) -> Result<(), StartError> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let flags = flags.with_default_ui_dir(Path::new(DEFAULT_UI_DIR));
    runtime.block_on(start_on(flags, roots, bind_tcp, signalled(), clock))
}

/// [`super::main`], `serve` on `clock` when there is one, trusting `roots` to fetch the issuers'
/// keys.
pub(super) fn main_on(args: Vec<OsString>, clock: Option<Clock>, roots: Roots) -> ExitCode {
    let args = match config_file::expand(args, config_file::read_file) {
        Ok(args) => args,
        Err(why) => {
            eprintln!("hostkeeper-coordinator: {why}");
            return ExitCode::from(2);
        }
    };
    let cli = match Cli::try_parse_from(args) {
        Ok(cli) => cli,
        Err(usage) => {
            let _ = usage.print();
            return ExitCode::from(if usage.use_stderr() { 2 } else { 0 });
        }
    };
    let _ = tracing_subscriber::fmt()
        .with_writer(std::io::stderr)
        .try_init();
    match cli.command {
        Command::Serve(flags) => match runtime(flags, clock, roots) {
            Ok(()) => ExitCode::SUCCESS,
            Err(why) => {
                eprintln!("hostkeeper-coordinator: {why}");
                ExitCode::from(1)
            }
        },
        Command::Backup(flags) => finish(backup(&flags, &FileLock)),
        Command::Restore(flags) => finish(restore(&flags, &FileLock)),
        Command::Export(flags) => finish(export(&flags, &FileLock, &wall_clock())),
        Command::SshCa(ssh) => finish(crate::ssh_ca::run(
            &ssh.command,
            wall_clock()(),
            &os_random(),
        )),
        Command::CheckCa(check) => finish(crate::ca_check::run(&check.command)),
    }
}

/// The binary ([`super::main`]), with `serve`'s clock `clock` (the seconds since the
/// coordinator's start it reads) in place of the time since its start, and `roots`, the roots it
/// trusts to fetch the issuers' keys, in place of the host's system store. The binary's other
/// verbs read neither.
#[must_use]
pub fn main_with_clock(args: Vec<OsString>, clock: Clock, roots: Roots) -> ExitCode {
    main_on(args, Some(clock), roots)
}
