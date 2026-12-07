//! `hostkeeper-coordinator serve`'s flags and start-up: read every file, bind the listeners,
//! print the start line, then serve until SIGTERM or SIGINT. The binary's other verbs: `backup`
//! and `restore` copy the state files `serve` keeps and put a copy back ([`crate::backup`]),
//! under the same lock; `export` writes the state the database holds into files of the file
//! store ([`crate::transfer`]).
//!
//! Everything is a flag; the coordinator reads no environment variable. `serve --config <file>`
//! takes flags from a TOML file, put in place of it before the arguments are parsed
//! ([`config_file`]). Without
//! `--enrollment-dir` it holds no CA key: its certificate and key are files the farm CA issued,
//! and the CA certificate it checks updaters against is a file too. With it, it is also the
//! hosts' CA ([`crate::enrollment`]): `--ca-key-file` is the CA's key (made with `--ca-init`),
//! the heartbeat listener serves the server certificate the start keeps in `--server-cert-file`
//! for the names of `--server-name` (and the reload tick of `--tls-reload-secs` renews while
//! the coordinator runs), lets a client without a certificate through the handshake,
//! and admits a client certificate of its own CA as well as one of `--client-ca`. The handlers
//! of `Enroll`, `Poll` and `Renew` are served as gRPC on the heartbeat listener
//! ([`crate::grpc`]). With enrollment, `--lan-listen` (the address of one interface, which the
//! server certificate names) serves what the heartbeat listener serves, with its TLS, to hosts
//! on the farm LAN. It places hosts by host group (`HostGroups`), whether or not it holds a group
//! yet, and reads no rollout file: `--rollout-file` is refused ([`StartError::RolloutFileRetired`]);
//! `--legacy-service` names the one whose heartbeat is the top level of a heartbeat;
//! the operator's tokens are those of `--tokens-file`, or the one token of
//! `--operator-token-file`. The private listener (`--private-listen`) serves CI's calls and the
//! operator's; it takes the address of one interface, or with `--private-listen-wildcard` a
//! wildcard address. With `--ui-dir` it also serves the static
//! files of that directory under `/ui/` (`crate::ui`); without the flag, the binary serves
//! [`DEFAULT_UI_DIR`], where the container image holds the operator web app, when that path is
//! a directory ([`Serve::with_default_ui_dir`]).
//! With `--health-listen` it also serves `/healthz` and `/readyz` in plain HTTP to a probe or the
//! edge's check (`crate::health`); a stop drains for `--drain-delay-secs` first (`config_stop.rs`).
//! How the sockets are bound is a function the caller gives ([`bind_tcp`] in the binary), so
//! the whole start can be driven over in-memory connections.
//!
//! Before it opens any state file, the start takes the lock of `<state-file>.lock`
//! ([`crate::lock`]) and holds it for as long as the coordinator runs, so a second `serve` on
//! the same files is refused. It then refuses to start over a restore that stopped partway
//! (`<state-file>.restore-unfinished`, [`crate::backup`]), opens the state files as one backend
//! ([`crate::store::Files`]) under the three stores and the spent ids of CI's tokens
//! (`<state-file>.jti`, [`crate::jti_file`]), and settles the marker of changes that were in
//! memory and not yet written when the coordinator stopped (`<ops-file>.halts.unfinished`,
//! [`crate::ops::Marker`]): removed when the ops file holds every change it lists, a refusal to
//! start naming those it does not hold, and a refusal, as the release before made, for a marker
//! that lists nothing this build reads.

use std::convert::Infallible;
use std::ffi::OsString;
use std::io;
use std::net::SocketAddr;
use std::num::{NonZeroU64, NonZeroUsize};
use std::path::{Path, PathBuf};
use std::pin::pin;
use std::process::ExitCode;
use std::sync::Arc;
use std::time::{Duration, Instant};

use clap::{Args, Parser, Subcommand};
use futures::future::{Either, select};
use hostkeeper_enrollment::ca::HOST_VALIDITY_SECS;
use hostkeeper_enrollment::enroll::DEFAULT_MAX_PENDING;
use hostkeeper_enrollment::fs::RealFs;
use hostkeeper_enrollment::validity::SystemClock;
use hostkeeper_oidc::{AllowList, HttpsKeys, Roots, Verifier};
use hostkeeper_tls::{Alpn, ClientAuth, TlsFiles, TlsSource};
use hostkeeper_wire::identity::{
    DEFAULT_HOST_ROLE_URI_PREFIX, DEFAULT_ROLE_URI_PREFIX, SanPrefixes,
};
use tokio::io::{AsyncRead, AsyncWrite};

use crate::accounts::AccountStore;
use crate::alerts::{
    DEFAULT_CAUSE_WINDOW_SECS, DEFAULT_CERT_WINDOW_SECS, DEFAULT_RESTARTS,
    DEFAULT_SILENT_HOST_SECS, DEFAULT_UNHEALTHY_SECS,
};
use crate::audit_file::wall_clock;
use crate::backup::{Backup, Restore, backup, finish, restore};
use crate::desired::DesiredStore;
use crate::enrollment::{Setup, StoreAt, os_random, setup};
use crate::fleet::{CLOCK_SKEW_AFTER, QUIET_START};
use crate::graceful::{Graceful, accept_until_stopped};
use crate::health::Serving;
use crate::host_groups::GroupName;
use crate::http::Surface;
use crate::initial_admin::{LoginFlags, watch_every};
use crate::inventory::RecordWindow;
use crate::layout::LayoutStore;
use crate::listen::{
    CLIENT_PATIENCE, Listener, MAX_CONNECTIONS, Remote, reload_every, serve_until_stopped, together,
};
use crate::lock::{FileLock, LockGuard, StateLock};
use crate::operator_keys::OperatorKeys;
use crate::ops::OpsStore;
use crate::prerequisites::HostPrerequisites;
use crate::proxy_protocol::{Proxies, ProxySource};
use crate::service::{Clock, Coordinator};
use crate::ssh_tunnel::run_poll;
use crate::store::Spent;
use crate::transfer::{Export, export};
use crate::ui::UiDir;
use crate::verdict_file::VerdictFile;

#[path = "config_error.rs"]
mod error;

/// The flags of the SSH user CA and the start's use of them.
#[path = "config_ssh.rs"]
mod ssh;
pub use ssh::{PasswordAuth, SigningKey, SshFlags, SshStartError};

#[path = "config_file.rs"]
mod config_file;

/// The flags of the Postgres store beside `--database-dsn-file`.
#[path = "config_database.rs"]
mod database;
pub use database::{DatabaseFlags, JobEvery};

pub use error::StartError;

/// The times the flags take, in seconds.
#[path = "config_secs.rs"]
mod secs;
use secs::{record_window_secs, request_ttl_secs};

/// The start's checks of the listen addresses.
#[path = "config_listen.rs"]
mod listen;

/// The stop: the drain delay, then the end of the connections.
#[path = "config_stop.rs"]
mod stop;

/// The addresses `serve` bound, the line it prints for them, and the socket it binds with.
#[path = "config_bound.rs"]
mod bound;
pub use bound::{Bound, bind_tcp, start_line};

/// The flags this release accepts and ignores: the MDM's, the Mac serial allowlist's and the
/// package proxy's.
#[path = "config_retired.rs"]
mod retired;
pub use retired::RetiredFlags;

/// The start's state files, opened as one backend once the markers a stop left beside them are
/// settled.
#[path = "config_state.rs"]
mod state;
pub(crate) use state::alert_thresholds;

#[cfg(test)]
pub(crate) use state::{
    refuse_unfinished_halt, refuse_unfinished_migrate, refuse_unfinished_restore, settle_unfinished,
};

/// How long the verifier waits before it fetches the issuer's keys again for an unknown `kid`.
const KEY_REFETCH: Duration = Duration::from_secs(30);

/// How long fetching the issuer's discovery document or keys may take.
const KEY_FETCH_TIMEOUT: Duration = Duration::from_secs(10);

/// The shortest `--host-cert-validity-secs`: a minute, so that half life (when the daemon
/// renews) is six of its 5-second steps away from the issuance.
pub const HOST_CERT_VALIDITY_FLOOR_SECS: u64 = 60;

/// `hostkeeper-coordinator`: tells each host's updater which version to run, each service by
/// its update plan, one service's rollout at a time.
#[derive(Clone, Debug, Parser)]
#[command(
    name = "hostkeeper-coordinator",
    version = crate::stamp::version()
)]
pub struct Cli {
    /// What to do.
    #[command(subcommand)]
    pub command: Command,
}

/// The verbs of the binary.
#[derive(Clone, Debug, Subcommand)]
#[expect(
    clippy::large_enum_variant,
    reason = "parsed once per process from its arguments; boxing `Serve` would change every caller for no saving"
)]
pub enum Command {
    /// Serve the heartbeat and private listeners, the LAN listener when `--lan-listen` is
    /// given and the health listener when `--health-listen` is, until SIGTERM or SIGINT.
    Serve(Serve),
    /// Copy the state of a stopped coordinator into a new directory, with the SHA-256 of each
    /// file in its manifest. The CA's key is not copied.
    Backup(Backup),
    /// Put a copy `backup` made back, into targets that hold no state.
    Restore(Restore),
    /// Write the state the database of --database-dsn-file holds into files of the file store
    /// that hold no state, and the rows of each table.
    Export(Export),
    /// Make the SSH user CA's key (`init`), or sign a certificate with it offline (`sign`).
    SshCa(crate::ssh_ca::SshCa),
    /// Check, reading only, that a copy of a CA's files is the CA the fleet trusts.
    CheckCa(crate::ca_check::CheckCa),
}

/// The flags of `serve`.
#[derive(Clone, Debug, Args)]
// The store of the enrollment's records: the directory or the database (which
// refuses the directory beside it, naming it, at start).
#[group(id = "records_store", args = ["enrollment_dir", "database_dsn_file"], multiple = true)]
pub struct Serve {
    /// A TOML file of flags of `serve`, each key a flag's name without `--` (a string or an integer
    /// is its value, `true` a flag with no value, an array the flag once per element), put in place
    /// of this flag before the others are parsed: a flag it gives may not be given again.
    #[arg(long, value_name = "FILE")]
    pub config: Option<PathBuf>,
    /// Where updaters dial (mutual TLS).
    #[arg(long)]
    pub heartbeat_listen: SocketAddr,
    /// The proxies the heartbeat listener reads a PROXY protocol header from.
    #[command(flatten)]
    pub proxy: listen::ProxyFlags,
    /// The private listener (TLS): where CI sets the desired state and reads the convergence
    /// with its OIDC token, and where an operator reads the status and acts with a token. It
    /// takes the address of one interface (loopback, a tunnel or a management network): a
    /// wildcard address is refused at start, unless --private-listen-wildcard is given.
    // The name this flag had, `--control-listen`, is a hidden alias; giving both is refused. It
    // is not in the doc comment above because that is the flag's help, which does not show it.
    #[arg(long, alias = "control-listen")]
    pub private_listen: SocketAddr,
    /// Take a wildcard --private-listen (`0.0.0.0` or `[::]`): the private listener then
    /// listens on every interface of the coordinator's network namespace. Give it only in a
    /// namespace whose interfaces are loopback and one private network, such as a container's
    /// on one overlay network, where the address of that interface is not known before the
    /// container starts. No address is trusted: what needs a token without the flag needs it
    /// with the flag.
    /// An address of one interface is taken with it as without it.
    #[arg(long)]
    pub private_listen_wildcard: bool,
    /// A third listener, on the farm LAN, for network-installed hosts, which have no tailnet:
    /// it serves what the heartbeat listener serves (`Enroll` and `Poll` with no client
    /// certificate, the heartbeat and `Renew` with a host's) and never the operator API, the
    /// JSON gateway or the UI. The server certificate names its IP address (the one of
    /// --lan-address with a wildcard) and each --lan-name, so a daemon dials it by either. It
    /// takes the address of one interface: a wildcard address is refused at start unless --lan-listen-wildcard is
    /// given with --lan-address. Requires --ca-key-file.
    #[arg(long, requires = "ca_key_file")]
    pub lan_listen: Option<SocketAddr>,
    /// The opt-in of a wildcard --lan-listen and the address it is reached at.
    #[command(flatten)]
    pub lan: listen::LanFlags,
    /// A health listener, plain HTTP with no TLS and no token, for a probe on this machine or the
    /// edge's check: `GET` and `HEAD` of `/healthz` (`200 ok` once every listener is bound) and of
    /// `/readyz` (`200 ok` while the coordinator takes traffic, `503` with `starting`,
    /// `store_unreachable` or `draining` otherwise) only. A loopback address or the address of one
    /// interface; a wildcard only with --health-listen-wildcard. Without it there is none.
    #[arg(long)]
    pub health_listen: Option<SocketAddr>,
    /// The opt-in of a wildcard --health-listen.
    #[command(flatten)]
    pub health: listen::HealthFlags,
    /// How long, from SIGTERM or SIGINT, the coordinator answers `503 draining` on `/readyz` and
    /// keeps accepting and serving on every listener before it stops: then the heartbeat, private
    /// and LAN listeners accept no more, held waits end, each open connection finishes, and it
    /// exits. 0 stops at once. Checked once at deploy against the edge's values: above its DNS
    /// refresh plus its healthy threshold times its check interval plus one interval.
    #[arg(long, default_value_t = 15)]
    pub drain_delay_secs: u64,
    /// The coordinator's certificate chain (PEM), issued by the farm CA with the role
    /// `coordinator`.
    #[arg(long)]
    pub tls_cert: PathBuf,
    /// The coordinator's private key (PEM).
    #[arg(long)]
    pub tls_key: PathBuf,
    /// The farm CA certificate or bundle (PEM) an updater's certificate must chain to.
    #[arg(long)]
    pub client_ca: PathBuf,
    /// The desired-state file of the file store: written by the coordinator, read back at
    /// start. Its directory must be writable by the coordinator. Exactly one of this and
    /// `--database-dsn-file`.
    #[arg(long, required_unless_present = "database_dsn_file")]
    pub state_file: Option<PathBuf>,
    /// The Postgres store: a file holding one libpq connection string in keyword form
    /// (`host=127.0.0.1 port=5432 dbname=hostkeeper user=hostkeeper password=<secret>
    /// sslmode=disable`), a regular file owned by the coordinator's user, mode 0600 or 0400, at
    /// most 4 KiB. The database holds everything the file store's files hold. Not taken beside
    /// --state-file, --ops-file, --enrollment-dir, --audit-max-bytes or
    /// --audit-retained-segments. Requires --halt-marker-file.
    #[arg(long, requires = "halt_marker_file")]
    pub database_dsn_file: Option<PathBuf>,
    /// With --database-dsn-file: the file, on a local disk that stays writable when the database is
    /// not, that lists the changes that stand in memory and are not yet committed. A start that
    /// finds it removes it when the database holds every change it lists, and refuses otherwise.
    #[arg(long, requires = "database_dsn_file")]
    pub halt_marker_file: Option<PathBuf>,
    /// The pool, the instance's row and the migrations of the database.
    #[command(flatten)]
    pub database: DatabaseFlags,
    /// The list of Xcode releases the coordinator reads.
    #[command(flatten)]
    pub xcode: crate::config_xcode::XcodeFlags,
    /// How a Mac's macOS update of a maintenance run is applied.
    #[command(flatten)]
    pub maintenance: crate::config_maintenance::MaintenanceFlags,
    /// The allow-list of CI's OIDC token: a TOML file with a `[remote_operator]` table. Its
    /// issuer, audience, event and runner rules apply to every token; its entries are also each
    /// package's trusted publishers until an operator changes the package's list in the state.
    #[arg(long)]
    pub oidc_config: PathBuf,
    /// The operator's tokens: a TOML file with a `[[token]]` table for each, with its `name` (1
    /// to 32 bytes of a-z, 0-9 and -) and the `sha256` of the token as lowercase hex, so the
    /// file holds no secret; mode 0600, owned by the coordinator's user. It is read again
    /// every `--tls-reload-secs`, so a token is revoked or replaced without a restart. Not
    /// beside `--operator-token-file`; one of the two or `--initial-admin-file` is required.
    #[arg(long)]
    pub tokens_file: Option<PathBuf>,
    /// The operator's SSH public keys for each host group: a TOML file with a
    /// `[host-groups.<name>]` table holding `keys = [...]` for each group that has keys. The
    /// daemon of each host in the group writes them into its login account's `authorized_keys`;
    /// a host in a group the file does not list is sent none. Public keys only, no secret: any
    /// regular file of at most 256 KiB. It is read again every `--tls-reload-secs`. Default: no
    /// host is sent keys.
    #[arg(long)]
    pub operator_keys_file: Option<PathBuf>,
    /// The host prerequisites of each host group: a TOML file with a `[host-groups.<name>]` table
    /// holding `prerequisites = [...]` for each group that needs one; today the one name
    /// `xcode-command-line-tools`, which the daemon of a Mac installs when the Mac lacks Apple's
    /// Command Line Tools. A host in a group the file does not list is sent none. No secret: any
    /// regular file of at most 64 KiB. It is read again every `--tls-reload-secs`. Default: no
    /// host is sent a set.
    #[arg(long)]
    pub host_prerequisites_file: Option<PathBuf>,
    /// A file holding one operator token, mode 0600, owned by the coordinator's user: the one
    /// token, named `operator`. Read once, at start. Not beside `--tokens-file`.
    #[arg(long)]
    pub operator_token_file: Option<PathBuf>,
    #[command(flatten)]
    pub login: LoginFlags,
    /// The SSH user CA and who may have a certificate.
    #[command(flatten)]
    pub ssh: SshFlags,
    #[command(flatten)]
    pub console: crate::console::ConsoleFlags,
    /// The ops file: what operators changed (exclusions, labels) and the audit ring, written
    /// by the coordinator and read back at start; created by the first change. Default: the
    /// state file's name with `.ops` added. Its directory must be writable by the
    /// coordinator. The audit file `<ops-file>.audit` is beside it.
    #[arg(long)]
    pub ops_file: Option<PathBuf>,
    /// The most bytes the audit file `<ops-file>.audit` holds before it is rotated: a line that
    /// would take it past this is written to a fresh file, and the full one is sealed as
    /// `<ops-file>.audit.<n>`. At least 1; 0 is refused. Default 16 MiB.
    #[arg(long)]
    pub audit_max_bytes: Option<NonZeroU64>,
    /// How many sealed segments of the audit file are kept: at each rotation the oldest beyond
    /// this are deleted. At least 1; 0 is refused. Default 8.
    #[arg(long)]
    pub audit_retained_segments: Option<NonZeroUsize>,
    /// Refused: `serve` reads no rollout file. The flag is accepted only to say so, at start,
    /// to an operator whose unit still names it; it is not in the help.
    #[arg(long, hide = true)]
    pub rollout_file: Option<PathBuf>,
    /// The flags of the MDM, the Mac serial allowlist and the package proxy: accepted and
    /// ignored for one release, and not in the help.
    #[command(flatten)]
    pub retired: RetiredFlags,
    /// The service whose heartbeat is the top level of a heartbeat, which a desired-state body
    /// without `service` sets and an allow-list entry without `services` admits. It names the
    /// service of the single-state desired file. Without it only the `services` entries of a
    /// heartbeat count.
    #[arg(long)]
    pub legacy_service: Option<String>,
    /// The prefix of the certificate URI that names a caller's role (`<prefix>updater`).
    #[arg(long, default_value = DEFAULT_ROLE_URI_PREFIX)]
    pub role_uri_prefix: String,
    /// The prefix of the certificate URI that names the role of the caller's host.
    #[arg(long, default_value = DEFAULT_HOST_ROLE_URI_PREFIX)]
    pub host_role_uri_prefix: String,
    /// How often the TLS files, the tokens file, the operator keys file, the host prerequisites
    /// file and the console's files are looked at again, in seconds.
    #[arg(long, default_value_t = 60, value_parser = clap::value_parser!(u64).range(1..))]
    pub tls_reload_secs: u64,
    /// The enrollment store of the file store: a directory of the coordinator's own holding the
    /// pending requests, the issued certificates, the approved hosts and the deny rows. With it
    /// (or with --database-dsn-file and --ca-key-file, the store then the database's) the
    /// coordinator is the hosts' CA: the heartbeat listener serves `--server-cert-file`, lets a
    /// client without a certificate through the handshake (each route then decides; only
    /// `Enroll` and `Poll` will answer one), and admits a host certificate of its CA.
    /// Requires --ca-key-file, --server-cert-file and --server-name.
    #[arg(long, requires_all = ["ca_key_file", "server_cert_file", "server_names"])]
    pub enrollment_dir: Option<PathBuf>,
    /// The CA's key: PKCS#8, mode 0600, owned by the coordinator's user (a file open to
    /// group or others, or a symbolic link, is refused). Its certificate is beside it, the same
    /// path with `.cert` added. Back both up once, sealed and offline. Turns enrollment on;
    /// requires --enrollment-dir or --database-dsn-file, --server-cert-file and --server-name.
    #[arg(long, requires_all = ["server_cert_file", "server_names"])]
    pub ca_key_file: Option<PathBuf>,
    /// Make the CA when --ca-key-file does not exist; without it a missing CA stops the start.
    /// The CA is made once: every daemon config pins its certificate's SHA-256.
    #[arg(long, requires = "ca_key_file")]
    pub ca_init: bool,
    /// The coordinator's server certificate, the CA certificate and its key, one PEM file
    /// (mode 0600) the coordinator writes: made at start when missing, within the last third
    /// of its validity, or naming other names than --server-name, --lan-name and --lan-listen.
    #[arg(long, requires = "ca_key_file")]
    pub server_cert_file: Option<PathBuf>,
    /// A DNS name of the coordinator, as daemons dial it: the server certificate names each
    /// one given, and the address of --lan-listen besides. A certificate that names other
    /// names than these is made again at start and at the reload tick.
    #[arg(long = "server-name", requires = "ca_key_file")]
    pub server_names: Vec<String>,
    /// How many enrollment requests may wait for an operator at once (default 256). A new
    /// request over it is refused `pending_full`; no waiting request is dropped for it, and a
    /// host posting its waiting request again is still answered.
    #[arg(long, requires = "ca_key_file", value_parser = clap::value_parser!(u64).range(1..))]
    pub max_pending_enrollments: Option<u64>,
    /// How long each host certificate the CA issues or renews is valid, in seconds: from 60
    /// (the daemon renews at half life, and looks every 5 seconds) to 604800, the CA's cap of 7
    /// days, which is the default. A certificate already issued keeps its validity; the next
    /// issuance or renewal takes the new one.
    #[arg(
        long,
        default_value_t = HOST_VALIDITY_SECS,
        requires = "ca_key_file",
        value_parser = clap::value_parser!(u64).range(HOST_CERT_VALIDITY_FLOOR_SECS..=HOST_VALIDITY_SECS)
    )]
    pub host_cert_validity_secs: u64,
    /// How long an enrollment request waits for an operator before it expires: a whole number
    /// and a unit, `s`, `m`, `h` or `d` (`90m`, `72h`), at least one second. An expired request
    /// is no longer approved, and its host is listed unenrolled; the host's key posted again
    /// waits anew. Requests are looked at every --tls-reload-secs.
    #[arg(long, default_value = "72h", requires = "ca_key_file", value_parser = request_ttl_secs)]
    pub enrollment_request_ttl: u64,
    /// How long the approval window of a new inventory record that names a role lasts when
    /// `Enrollment.AddRecord` names none: a whole number and a unit, `s`, `m`, `h` or `d`
    /// (`90m`, `24h`), at least one second, and no longer than --record-approve-max. While the
    /// window is open a pending request that matches the record exactly is approved by the
    /// coordinator itself. Needs no --enrollment-dir.
    #[arg(long, default_value = "24h", value_parser = record_window_secs)]
    pub record_approve_for: u64,
    /// The longest approval window an inventory record may be given, `Enrollment.AddRecord` and
    /// `Enrollment.OpenRecord` alike: a whole number and a unit, `s`, `m`, `h` or `d` (`7d`),
    /// at least one second. A longer window is refused `invalid_window`.
    #[arg(long, default_value = "7d", value_parser = record_window_secs)]
    pub record_approve_max: u64,
    /// A directory of static files (the operator web app) that the private listener serves
    /// under `/ui/`, to `GET` and `HEAD` only: `/ui/` is its `index.html`, and only files ending
    /// in .html, .css, .js, .json, .svg, .png or .ico of at most 4 MiB inside it are served.
    /// The files need no token; the operator API they call does. It must be a directory at
    /// start. Without it, /usr/share/hostkeeper-coordinator/ui is served when it is a
    /// directory (the container image holds the web app there), and otherwise no file is
    /// served.
    #[arg(long)]
    pub ui_dir: Option<PathBuf>,
    /// How long after its start the coordinator orders nothing, in seconds, so that it hears
    /// the fleet first and knows which hosts hold an update slot. At least two heartbeat
    /// intervals (30); a lower value is refused at start.
    #[arg(long, default_value_t = QUIET_START.as_secs())]
    pub quiet_secs: u64,
    /// How far, in seconds, the time a host's heartbeat says may be from the coordinator's wall
    /// clock, either way, before the heartbeat counts as skewed: `Hosts.List` and `Hosts.Get`
    /// answer each host's count since the start (`clock_skew_beats`). Nothing else reads it.
    #[arg(long, default_value_t = CLOCK_SKEW_AFTER.as_secs())]
    pub clock_skew_secs: u64,
    /// How many services may have a live rollout at once, 1 to 16: a service whose rollout is
    /// not live (none of its hosts updating or baking, and its update plan not under way) orders
    /// no host while this many others are (by package across host groups, queued in set order).
    #[arg(
        long,
        default_value_t = 1,
        value_parser = clap::builder::RangedU64ValueParser::<usize>::new().range(1..=16)
    )]
    pub live_rollouts: usize,
    /// How long each of the two reads of `Repositories.Discover` and `Repositories.Add` (a
    /// repository's descriptor, then its keyring) may take, in seconds.
    #[arg(
        long,
        default_value_t = crate::repository_discover::DISCOVER_SECS,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub repository_discover_secs: u64,
    /// The most bytes of a repository's descriptor `Repositories.Discover` and `Add` read, 1 to
    /// 65536 (the descriptor's own bound).
    #[arg(
        long,
        default_value_t = crate::repository_discover::DESCRIPTOR_MAX_BYTES,
        value_parser = clap::builder::RangedU64ValueParser::<usize>::new().range(1..=65536)
    )]
    pub repository_descriptor_max_bytes: usize,
    /// How long a host the coordinator has heard from may go without a heartbeat before it is an
    /// alert (`silent_host`), in seconds.
    #[arg(
        long,
        default_value_t = DEFAULT_SILENT_HOST_SECS,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub alert_silent_host_secs: u64,
    /// How long before the certificate the coordinator serves its hosts expires it is an alert
    /// (`cert_near_expiry`), in seconds; 0 alerts only once it has expired.
    #[arg(long, default_value_t = DEFAULT_CERT_WINDOW_SECS)]
    pub alert_cert_window_secs: u64,
    /// How long a managed service of a host may be unhealthy before it is an alert
    /// (`service_unhealthy`), in seconds; it is critical once it has been unhealthy for 30
    /// minutes.
    #[arg(
        long,
        default_value_t = DEFAULT_UNHEALTHY_SECS,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub alert_unhealthy_secs: u64,
    /// How many restarts of a managed service's units in 10 minutes a host may report before
    /// more are an alert (`service_crash_loop`).
    #[arg(long, default_value_t = DEFAULT_RESTARTS)]
    pub alert_restarts: u32,
    /// How long before a host's boot a hardware record of the boot before may be and still be
    /// named the likely cause of an unhealthy or crash-looping service of the boot, in seconds.
    #[arg(long, default_value_t = DEFAULT_CAUSE_WINDOW_SECS)]
    pub alert_cause_window_secs: u64,
}

/// The directory the binary serves under `/ui/` when `--ui-dir` is absent and this path is a
/// directory: where the coordinator's container image holds the operator web app
/// (`packaging/container/Dockerfile`).
pub const DEFAULT_UI_DIR: &str = "/usr/share/hostkeeper-coordinator/ui";

impl Serve {
    /// These flags with `--ui-dir` set to `default` when the flag is absent and `default` is a
    /// directory (a symbolic link to one included). A `--ui-dir` that was given is kept as
    /// given, a directory or not, so [`build`] still refuses one that is not. Anything else at
    /// `default` (nothing, a file, a path that cannot be read) leaves the flag absent, and no
    /// file is served.
    #[must_use]
    pub fn with_default_ui_dir(mut self, default: &Path) -> Self {
        if self.ui_dir.is_none() && default.is_dir() {
            self.ui_dir = Some(default.to_owned());
        }
        self
    }
}

/// What a running coordinator is made of.
pub struct Parts {
    /// The coordinator.
    pub coordinator: Arc<Coordinator>,
    /// The heartbeat listener's TLS (client certificates required).
    pub heartbeat_tls: TlsSource,
    /// The private listener's TLS.
    pub control_tls: TlsSource,
    /// Where to bind the heartbeat listener.
    pub heartbeat_listen: SocketAddr,
    /// The sources whose connections to the heartbeat listener start with a PROXY protocol header.
    pub heartbeat_proxies: Vec<ProxySource>,
    /// Where to bind the private listener.
    pub control_listen: SocketAddr,
    /// Where to bind the LAN listener, when there is one. It serves the heartbeat listener's
    /// TLS and surface.
    pub lan_listen: Option<SocketAddr>,
    /// Where to bind the health listener (`--health-listen`), when there is one.
    pub health_listen: Option<SocketAddr>,
    /// How often to look at the TLS files and the tokens file.
    pub reload: Duration,
    /// The lock of the state files, held for as long as the coordinator runs: dropping the
    /// parts lets it go.
    pub lock: LockGuard,
}

/// Reads every file the flags name and builds what runs, under the lock of the state files
/// ([`FileLock`]). Fetches nothing: the issuer's keys are fetched on the first token.
///
/// # Errors
/// [`StartError`]: a file is missing, unreadable or refused (the text names the flag or the
/// file; the ops file must be one this build reads), `--ui-dir` is missing or not a directory,
/// `--private-listen` (without `--private-listen-wildcard`), `--lan-listen` (without `--lan-listen-wildcard`) or `--lan-address` is a wildcard
/// address, a `--lan-name` is no DNS name, `--health-listen` is a wildcard address (without
/// `--health-listen-wildcard`), `--quiet-secs` is below two
/// heartbeat intervals,
/// another coordinator holds the lock of the state files, a halt was being written when the
/// coordinator stopped, both token flags or neither is given, an allow-list entry names no
/// services with no legacy service set or names a host group by a name that is no group name,
/// `--rollout-file` is given (it is not read: hosts are placed by the `HostGroups` calls), the two URI
/// prefixes are refused.
pub fn build(flags: &Serve, roots: Roots) -> Result<Parts, StartError> {
    build_with(flags, roots, &FileLock)
}

/// [`build`], with the lock of the state files taken by `lock`.
///
/// # Errors
/// [`StartError`], as [`build`].
pub fn build_with(flags: &Serve, roots: Roots, lock: &dyn StateLock) -> Result<Parts, StartError> {
    if flags.rollout_file.is_some() {
        return Err(StartError::RolloutFileRetired);
    }
    for name in flags.retired.given() {
        tracing::warn!(flag = name, "retired, ignored");
    }
    listen::check_listen(flags)?;
    if flags.quiet_secs < QUIET_START.as_secs() {
        return Err(StartError::QuietBelowFloor {
            secs: flags.quiet_secs,
            floor: QUIET_START.as_secs(),
        });
    }

    let record_window = RecordWindow::new(flags.record_approve_for, flags.record_approve_max)?;

    let tokens = state::operator_tokens(flags)?;
    let operator_keys = match &flags.operator_keys_file {
        Some(path) => OperatorKeys::from_file(path)?,
        None => OperatorKeys::default(),
    };
    let prerequisites = match &flags.host_prerequisites_file {
        Some(path) => HostPrerequisites::from_file(path)?,
        None => HostPrerequisites::default(),
    };
    let console = flags.console.console()?;
    let oidc = AllowList::from_file(&flags.oidc_config)?;
    let prefixes = SanPrefixes::new(&flags.role_uri_prefix, &flags.host_role_uri_prefix)?;
    let legacy = flags.legacy_service.as_deref();
    for (n, entry) in oidc.entries().iter().enumerate() {
        let names = entry.host_groups.iter().flatten();
        if let Some(name) = names.into_iter().find(|g| g.parse::<GroupName>().is_err()) {
            return Err(StartError::OidcEntryHostGroup {
                entry: n + 1,
                name: name.clone(),
            });
        }
        if entry.services.is_none() && legacy.is_none() {
            return Err(StartError::OidcEntryUnnamed(n + 1));
        }
    }
    let keys = HttpsKeys::new(&oidc.entries()[0].issuer, roots.clone(), KEY_FETCH_TIMEOUT)
        .map_err(StartError::Keys)?;
    // The wall clock is read for the validity of CI's tokens and the expiry of their spent
    // ids, and for nothing the coordinator decides.
    let oidc_clock = hostkeeper_oidc::system_clock();
    let state::Opened {
        backend,
        loaded,
        marker,
        held,
        records,
        ledger,
        book,
        database,
    } = state::open_store(flags, legacy, lock, &oidc_clock)?;
    let verifier = Verifier::new(
        oidc.clone(),
        Arc::new(keys),
        KEY_REFETCH,
        Arc::clone(&oidc_clock),
        Arc::new(Spent::new(Arc::clone(&backend), loaded.spent, oidc_clock)),
    );
    let desired = DesiredStore::over(Arc::clone(&backend), loaded.desired).by_groups_only();
    let ops = OpsStore::over(Arc::clone(&backend), loaded.ops)
        .with_facts(loaded.facts)
        .with_marker(marker)
        .with_record_window(record_window);
    let accounts = AccountStore::over(Arc::clone(&backend), loaded.accounts);
    let layout = LayoutStore::over(Arc::clone(&backend), loaded.layout);
    let verdicts = VerdictFile::over(backend, loaded.verdicts);
    let ui = flags.ui_dir.as_deref().map(UiDir::new).transpose()?;
    let interval = Duration::from_secs(flags.tls_reload_secs);
    let files = |client_ca| TlsFiles {
        cert: flags.tls_cert.clone(),
        key: flags.tls_key.clone(),
        client_ca,
    };
    let origin = Instant::now();
    let clock: Clock = Arc::new(move || origin.elapsed());
    let mut coordinator = Coordinator::new(desired, Arc::new(verifier), tokens, clock)
        .with_legacy_service(legacy.map(str::to_owned))
        // The allow-list's entries are each package's trusted publishers until the state holds
        // the package's own (docs/deploy/ci-client.md, "Trusted publishers").
        .with_allow_list(&oidc, legacy)
        .with_quiet(Duration::from_secs(flags.quiet_secs))
        .with_live_rollouts(flags.live_rollouts)
        .with_clock_skew(Duration::from_secs(flags.clock_skew_secs))
        .with_prefixes(prefixes)
        .with_ops(ops)
        .with_verdicts(verdicts)
        .with_accounts(accounts)
        .with_layout(layout)
        .with_ui(ui)
        .with_operator_keys(operator_keys)
        .with_host_prerequisites(prerequisites)
        .with_console(console)
        .with_alert_thresholds(alert_thresholds(flags))
        .with_repository_origin(crate::repository_origin::RepositoryOrigin::new(
            roots.clone(),
        )?)
        .with_discovery(
            Duration::from_secs(flags.repository_discover_secs),
            flags.repository_descriptor_max_bytes,
        );
    coordinator = state::with_initial_admin(coordinator, flags, database.as_ref())?;
    coordinator = state::with_login(coordinator, flags, database.as_ref())?;
    coordinator = state::with_side_stores(coordinator, flags, database.as_ref())?;
    coordinator = ssh::attach(coordinator, flags, ledger, book, &os_random())?;
    let store = match (&flags.enrollment_dir, records) {
        (Some(dir), _) => Some(StoreAt::Dir(dir)),
        (None, Some(records)) => Some(StoreAt::Records(records)),
        (None, None) if flags.ca_key_file.is_some() => return Err(StartError::NoEnrollmentStore),
        (None, None) => None,
    };
    let heartbeat_tls = match (store, &flags.ca_key_file, &flags.server_cert_file) {
        (Some(store), Some(ca_key), Some(server_cert)) => {
            // The LAN listener's address, an IPv4 one written as IPv6 named as IPv4.
            let lan_ips: Vec<_> = flags.lan.named(flags.lan_listen).into_iter().collect();
            // The DNS names: those of --server-name and those of --lan-name.
            let dns_names = flags.lan.dns_names(&flags.server_names);
            let max_pending = flags
                .max_pending_enrollments
                .map_or(DEFAULT_MAX_PENDING, |max| {
                    usize::try_from(max).unwrap_or(usize::MAX)
                });
            let enrollment = setup(
                Arc::new(RealFs),
                &Setup {
                    store,
                    ca_key,
                    ca_init: flags.ca_init,
                    server_cert,
                    server_names: &dns_names,
                    server_ips: &lan_ips,
                },
                Arc::new(SystemClock),
                os_random(),
            )?
            .with_max_pending(max_pending)
            .with_request_ttl(flags.enrollment_request_ttl)
            .with_host_validity_secs(flags.host_cert_validity_secs)
            .with_host_role_uri_prefix(coordinator.prefixes().host_role());
            let client = ClientAuth {
                optional: true,
                extra_roots: vec![enrollment.ca_bundle().certificate_der().to_vec()],
            };
            coordinator = coordinator.with_enrollment(Arc::new(enrollment));
            coordinator.record_unrecorded();
            let served = TlsFiles {
                cert: server_cert.clone(),
                key: server_cert.clone(),
                client_ca: Some(flags.client_ca.clone()),
            };
            TlsSource::files_with("heartbeat", served, interval, Alpn::H2AndHttp1, client)?
        }
        // clap requires --ca-key-file, --server-cert-file and --server-name together.
        _ => TlsSource::files("heartbeat", files(Some(flags.client_ca.clone())), interval)?,
    };
    Ok(Parts {
        coordinator: Arc::new(coordinator),
        heartbeat_tls,
        control_tls: TlsSource::files("control", files(None), interval)?,
        heartbeat_listen: flags.heartbeat_listen,
        heartbeat_proxies: flags.proxy.heartbeat_proxy_protocol_from.clone(),
        control_listen: flags.private_listen,
        lan_listen: flags.lan_listen,
        health_listen: flags.health_listen,
        reload: interval,
        lock: held,
    })
}

/// Binds the listeners with `bind` (which answers the address bound and the function that
/// accepts connections): the health listener first when there is one, which from then on
/// answers `starting` until the rest are bound; then the heartbeat listener, the private one,
/// the LAN listener when there is one; calls `ready` with their addresses, and serves until the future is dropped.
/// The LAN listener serves the heartbeat listener's TLS and surface. It never returns `Ok`.
///
/// # Errors
/// An address cannot be bound.
pub async fn run<Bind, Binding, Accept, Next, Stream>(
    parts: Parts,
    bind: Bind,
    ready: impl FnOnce(Bound),
) -> Result<Infallible, StartError>
where
    Bind: Fn(SocketAddr) -> Binding,
    Binding: Future<Output = io::Result<(SocketAddr, Accept)>>,
    Accept: FnMut() -> Next + Send,
    Next: Future<Output = io::Result<Stream>> + Send,
    Stream: AsyncRead + AsyncWrite + Remote + Unpin + Send + 'static,
{
    run_as(parts, bind, ready, Serving::default(), Graceful::default()).await
}

/// [`run`], its health listener saying what `serving` holds ([`start`] drains it), and its
/// heartbeat, private and LAN listeners stopping together when `graceful` is told to stop.
async fn run_as<Bind, Binding, Accept, Next, Stream>(
    parts: Parts,
    bind: Bind,
    ready: impl FnOnce(Bound),
    serving: Serving,
    graceful: Graceful,
) -> Result<Infallible, StartError>
where
    Bind: Fn(SocketAddr) -> Binding,
    Binding: Future<Output = io::Result<(SocketAddr, Accept)>>,
    Accept: FnMut() -> Next + Send,
    Next: Future<Output = io::Result<Stream>> + Send,
    Stream: AsyncRead + AsyncWrite + Remote + Unpin + Send + 'static,
{
    let (health, probing) = match parts.health_listen {
        Some(addr) => {
            let (addr, accept) = bind(addr).await?;
            tracing::info!(%addr, "serving the health listener");
            let probing = crate::health::serve(
                accept,
                Arc::clone(&parts.coordinator),
                serving.clone(),
                CLIENT_PATIENCE,
                MAX_CONNECTIONS,
            );
            (Some(addr), Either::Left(probing))
        }
        None => (None, Either::Right(std::future::pending())),
    };
    let rest = run_listeners(parts, bind, graceful, |bound| {
        ready(Bound { health, ..bound });
        serving.set();
    });
    match select(pin!(probing), pin!(rest)).await {
        Either::Left((never, _)) => match never {},
        Either::Right((ended, _)) => ended,
    }
}

/// [`run`] past the health listener: binds the other listeners, calls `ready` with their
/// addresses (`health` none), and serves them until the future is dropped; once `graceful` is
/// told to stop they accept no more, while the periodic work and the connections go on.
async fn run_listeners<Bind, Binding, Accept, Next, Stream>(
    parts: Parts,
    bind: Bind,
    graceful: Graceful,
    ready: impl FnOnce(Bound),
) -> Result<Infallible, StartError>
where
    Bind: Fn(SocketAddr) -> Binding,
    Binding: Future<Output = io::Result<(SocketAddr, Accept)>>,
    Accept: FnMut() -> Next + Send,
    Next: Future<Output = io::Result<Stream>> + Send,
    Stream: AsyncRead + AsyncWrite + Remote + Unpin + Send + 'static,
{
    // The lock of the state files is held for as long as this serves.
    let _held = parts.lock;
    let (heartbeat_addr, heartbeat_accept) = bind(parts.heartbeat_listen).await?;
    let (control_addr, control_accept) = bind(parts.control_listen).await?;
    let lan = match parts.lan_listen {
        Some(addr) => Some(bind(addr).await?),
        None => None,
    };
    ready(Bound {
        heartbeat: heartbeat_addr,
        control: control_addr,
        lan: lan.as_ref().map(|(addr, _)| *addr),
        health: None,
    });
    let lan = lan.map(|(_, accept)| Listener {
        accept,
        tls: parts.heartbeat_tls.clone(),
        surface: Surface::Heartbeat,
    });
    let heartbeat = Listener {
        accept: heartbeat_accept,
        tls: parts.heartbeat_tls.clone(),
        surface: Surface::Heartbeat,
    };
    let control = Listener {
        accept: control_accept,
        tls: parts.control_tls.clone(),
        surface: Surface::Control,
    };
    let tokens = parts.coordinator.tokens().clone();
    let operator_keys = parts.coordinator.operator_keys().clone();
    let prerequisites = parts.coordinator.host_prerequisites().clone();
    let console = parts.coordinator.console().files().clone();
    let enrollment = parts.coordinator.enrollment().cloned();
    let coordinator = parts.coordinator;
    let observing = crate::jobs::periodic(Arc::clone(&coordinator));
    let adopting = watch_every(Arc::clone(&coordinator), parts.reload);
    // The tunnels' poll, which closes the ones that must close; it waits for ever without tunnels.
    let polling = run_poll(Arc::clone(&coordinator));
    // Every console session open before this start ended with the one that held it.
    coordinator.console_started();
    let sweeping = crate::console::sweep_every(Arc::clone(&coordinator));
    // Without a LAN listener, a future that never finishes stands in for it. Only the heartbeat
    // listener reads a PROXY protocol header, and only from the sources of its flag.
    let serving_one = |listener, coordinator, proxies| {
        let stops = graceful.clone();
        serve_until_stopped(
            listener,
            coordinator,
            CLIENT_PATIENCE,
            MAX_CONNECTIONS,
            stops,
            proxies,
        )
    };
    let none = Proxies::default;
    let serving_lan = match lan {
        Some(lan) => Either::Left(serving_one(lan, Arc::clone(&coordinator), none())),
        None => Either::Right(std::future::pending()),
    };
    let (for_heartbeat, for_control) = (Arc::clone(&coordinator), Arc::clone(&coordinator));
    let proxies = Proxies::new(&parts.heartbeat_proxies);
    let serving = together(
        serving_one(heartbeat, for_heartbeat, proxies),
        serving_one(control, for_control, none()),
    );
    let accepting = accept_until_stopped(&graceful, together(serving, serving_lan));
    let expire = !coordinator.claims_jobs();
    let reloading = reload_every(
        enrollment.map(|enrollment| (enrollment, expire)),
        vec![parts.heartbeat_tls, parts.control_tls],
        tokens,
        operator_keys,
        prerequisites,
        console,
        parts.reload,
    );
    let all = together(
        accepting,
        together(
            reloading,
            together(observing, together(adopting, together(polling, sweeping))),
        ),
    );
    // On the heap: the futures together are too large for a stack of a test's thread.
    match Box::pin(all).await {}
}

/// Resolves on SIGTERM or SIGINT.
async fn signalled() -> io::Result<()> {
    use tokio::signal::unix::{SignalKind, signal};
    let mut term = signal(SignalKind::terminate())?;
    let mut int = signal(SignalKind::interrupt())?;
    select(pin!(term.recv()), pin!(int.recv())).await;
    Ok(())
}

/// Runs the coordinator, its sockets bound by `bind` and the issuer's keys fetched trusting
/// `roots`, until `stop` resolves and it has stopped: `--drain-delay-secs` of draining, then the
/// end of its connections (`config_stop.rs`).
///
/// # Errors
/// [`StartError`]: the start is refused ([`build`]), an address cannot be bound, or `stop`
/// failed.
pub async fn start<Bind, Binding, Accept, Next, Stream>(
    flags: Serve,
    roots: Roots,
    bind: Bind,
    stop: impl Future<Output = io::Result<()>>,
) -> Result<(), StartError>
where
    Bind: Fn(SocketAddr) -> Binding,
    Binding: Future<Output = io::Result<(SocketAddr, Accept)>>,
    Accept: FnMut() -> Next + Send,
    Next: Future<Output = io::Result<Stream>> + Send,
    Stream: AsyncRead + AsyncWrite + Remote + Unpin + Send + 'static,
{
    let parts = build(&flags, roots)?;
    let coordinator = Arc::clone(&parts.coordinator);
    let (health, graceful) = (Serving::default(), Graceful::default());
    let print = |bound: Bound| println!("{}", start_line(&bound));
    let serving = run_as(parts, bind, print, health.clone(), graceful.clone());
    let delay = Duration::from_secs(flags.drain_delay_secs);
    stop::stopped(&coordinator, stop, delay, health, &graceful, serving).await
}

/// Builds the runtime and runs the coordinator on it until a signal, serving
/// [`DEFAULT_UI_DIR`] when `--ui-dir` is absent and that path is a directory.
fn runtime(flags: Serve) -> Result<(), StartError> {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let flags = flags.with_default_ui_dir(Path::new(DEFAULT_UI_DIR));
    runtime.block_on(start(flags, Roots::System, bind_tcp, signalled()))
}

/// The binary: flags in, exit code out. Bad flags are exit 2; a failed start, backup, restore,
/// export or `ssh-ca` verb, and a CA copy `check-ca` refuses, are exit 1; SIGTERM or SIGINT, a
/// backup made, a restore or export done, and a CA copy `check-ca` passes are exit 0.
/// `serve` without
/// `--ui-dir` serves [`DEFAULT_UI_DIR`] when it is a directory ([`Serve::with_default_ui_dir`]).
#[must_use]
pub fn main(args: Vec<OsString>) -> ExitCode {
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
        Command::Serve(flags) => match runtime(flags) {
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
