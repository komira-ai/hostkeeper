# =============================================================================
# defaults.mojo -- the defaults and fixed names of the command line.
# =============================================================================
#
# The port of the constants of crates/hostkeeper-daemon/src/cli.rs (lines 97-147). The
# `--config`, `--state-dir`, `--packages-dir` and `--facts-file` defaults, the bounds of the
# two wait flags, the two environment variables systemd sets for a notify unit, and the
# fixed paths of the daemon's helper files.
#
# Deviations from the Rust: `DEFAULT_PACKAGE_LOCK_WAIT_SECS` and `ROOT_UID` are defined once, in
# `settings`, and imported here (so that `file_replace` and `repository_ports` need not import
# this module); the Rust `ROOT` identity owner is the number `ROOT_UID`. `std::time::Duration`
# constants are `_SECS` integers. `DEFAULT_HEARTBEAT_SECS` is the Rust `hostkeeper_link` constant
# (heartbeater.rs), kept here until that crate's port lands. `EXIT_USAGE` and `PROGRAM` are clap's
# usage status and the command name. The Mac's `CA_BUNDLE_MACOS` is in `host_files` and its
# signers file is `hostkeeper_install.macos_signers.SIGNERS_FILE`. `DEFAULT_KEEP_VERSIONS` and `MAX_KEEP_VERSIONS` are `prune`'s;
# `EXIT_FAILED`, `EXIT_CONFIG` and `EXIT_LOCKED` are `settings`'s.
# =============================================================================

from hostkeeper_daemon.settings import DEFAULT_PACKAGE_LOCK_WAIT_SECS, ROOT_UID

comptime DEFAULT_CONFIG = "/etc/hostkeeper/hostkeeper.toml"
"""The default of `--config`."""

comptime STORES_FILE = "/etc/hostkeeper/stores.toml"
"""The host's stores, beside the daemon config."""

comptime DEFAULT_STATE_DIR = "/var/lib/updater/state"
"""The default of `--state-dir`."""

comptime DEFAULT_PACKAGES_DIR = "/var/lib/hostkeeper/packages"
"""The default of `--packages-dir`."""

comptime DEFAULT_FACTS_FILE = "/var/lib/hostkeeper/facts.json"
"""The default of `--facts-file`."""

comptime MAX_PACKAGE_LOCK_WAIT_SECS: UInt64 = 3600
"""The largest `--package-lock-wait-secs`: an hour, the longest wait a step may ask for."""

comptime DEFAULT_LAUNCHD_UNLOAD_SECS: UInt64 = 300
"""The default of `--launchd-unload-secs`: five minutes (the flag exists on every platform)."""

comptime MAX_LAUNCHD_UNLOAD_SECS: UInt64 = 3600
"""The largest `--launchd-unload-secs`: an hour."""

comptime NOTIFY_SOCKET = "NOTIFY_SOCKET"
"""The variable systemd sets for a `Type=notify` unit: the address of its notify socket."""

comptime WATCHDOG_USEC = "WATCHDOG_USEC"
"""The variable systemd sets for a unit with `WatchdogSec=`; the daemon reads only whether it is set."""

comptime GH_BINARY = "/usr/lib/hostkeeper/gh"
"""The pinned `gh` that checks an attestation, on a Linux host (the daemon runs none)."""

comptime SIGSTORE_TRUSTED_ROOT = "/usr/lib/hostkeeper/trusted_root.json"
"""The Sigstore trusted root, on a Linux host (the daemon reads none)."""

comptime DEADMAN_POLL_SECS: UInt64 = 1
"""How often each service's dead-man looks at its running step on a host, in seconds."""

comptime PKI_DIR = "/etc/updater/pki"
"""The pki directory: the host's key and its certificate generations."""

comptime ENROLL_TIMEOUT_SECS: UInt64 = 30
"""How long the enrollment loop's connection, handshake and each call to the coordinator may take."""

comptime AGETTY_DEADLINE_SECS: UInt64 = 10
"""How long `agetty --reload` may run."""

comptime AGETTY_OUTPUT_CAP: Int = 4096
"""How much of `agetty --reload`'s standard output is read: its exit alone is judged."""

comptime DEFAULT_HEARTBEAT_SECS: UInt64 = 15
"""The heartbeat period when the daemon is given none (`hostkeeper_link`'s default)."""

comptime EXIT_USAGE: UInt8 = 2
"""The status of a usage error (clap's)."""

comptime PROGRAM = "hostkeeper"
"""The command's name (`#[command(name = "hostkeeper")]`)."""
