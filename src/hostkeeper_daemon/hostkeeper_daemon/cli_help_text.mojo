# =============================================================================
# cli_help_text.mojo -- the help texts of the `hostkeeper` command line.
# =============================================================================
#
# The texts clap 4.6.7 renders for the program and for each command (`render_long_help()` for `--help`, `render_help()` for
# `-h`), with no colour and no wrapping (the Rust build has clap's `derive` feature alone: no `wrap_help`, so the terminal
# width is the fixed 100 clap uses when it has none, and no line is broken). They are constants here, held to the golden files
# `crates/hostkeeper-daemon/tests/fixtures/shared/cli/help_<name>.txt` by a Rust test and by a Mojo test, the way
# `hostkeeper_hk`'s help is held to `crates/hostkeeper-hk/tests/golden/*.txt`.
#
# Deviations from the Rust:
#   * There is no clap to run: the texts were laid out by hand from clap_builder 4.6.7's `help_template.rs` (the doc comments of
#     cli.rs, local.rs and maintenance_hook.rs, one paragraph each, joined with a space and the final `.` dropped; the order
#     of the flags; a long help puts every flag's text on the next line with a blank line between flags, and a line of ten
#     spaces before `[default: ...]`; a short help puts a flag's text on the next line only when it would not fit the aligned
#     column). Until the goldens are captured from a run of clap the equality test is the one that can find a slip.
#   * `ci`, `ctl`, `admin` and the other removed verbs are not listed: the Rust program lists none either.
#   * `version_line` is the text of clap's `DisplayVersion` (`hostkeeper <version>`), whose version is `stamp.version()`.
# =============================================================================

from hostkeeper_daemon.defaults import PROGRAM
from hostkeeper_daemon.stamp import version

comptime HELP_TOP_LONG = (
    "hostkeeper: keeps a host's services on the versions its coordinator orders\n"
    "\n"
    "Usage: hostkeeper <COMMAND>\n"
    "\n"
    "Commands:\n"
    "  daemon            Run the daemon: the one root process of the host\n"
    "  maintenance-hook  Run a step of the maintenance hook: the OS work of a maintenance run, which the daemon runs as it runs a hook's step\n"
    "  activate          Switch a service to a version the host keeps, with no fetch and no network: root's rollback with the coordinator down. Stop the daemon first\n"
    "  pin               Pin a service at a version the host keeps: the daemon holds the coordinator's orders for it until `unpin`, or a coordinator force to that version\n"
    "  unpin             Remove a service's pin: the daemon follows the coordinator again\n"
    "  renew             Ask the daemon to renew the host's certificate now, for the key it holds, as it does at the middle of the certificate's validity: no new key and no approval\n"
    "  help              Print this message or the help of the given subcommand(s)\n"
    "\n"
    "Options:\n"
    "  -h, --help\n"
    "          Print help\n"
    "\n"
    "  -V, --version\n"
    "          Print version\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper`."""

comptime HELP_TOP_SHORT = (
    "hostkeeper: keeps a host's services on the versions its coordinator orders\n"
    "\n"
    "Usage: hostkeeper <COMMAND>\n"
    "\n"
    "Commands:\n"
    "  daemon            Run the daemon: the one root process of the host\n"
    "  maintenance-hook  Run a step of the maintenance hook: the OS work of a maintenance run, which the daemon runs as it runs a hook's step\n"
    "  activate          Switch a service to a version the host keeps, with no fetch and no network: root's rollback with the coordinator down. Stop the daemon first\n"
    "  pin               Pin a service at a version the host keeps: the daemon holds the coordinator's orders for it until `unpin`, or a coordinator force to that version\n"
    "  unpin             Remove a service's pin: the daemon follows the coordinator again\n"
    "  renew             Ask the daemon to renew the host's certificate now, for the key it holds, as it does at the middle of the certificate's validity: no new key and no approval\n"
    "  help              Print this message or the help of the given subcommand(s)\n"
    "\n"
    "Options:\n"
    "  -h, --help     Print help\n"
    "  -V, --version  Print version\n"
)
"""The short help (`-h`; also what `hostkeeper` with no word prints, to standard error) of `hostkeeper`."""

comptime HELP_DAEMON_LONG = (
    "Run the daemon: the one root process of the host\n"
    "\n"
    "Usage: hostkeeper daemon [OPTIONS]\n"
    "\n"
    "Options:\n"
    "      --config <CONFIG>\n"
    "          The daemon config: root-owned, not writable by group or others\n"
    "          \n"
    "          [default: /etc/hostkeeper/hostkeeper.toml]\n"
    "\n"
    "      --state-dir <STATE_DIR>\n"
    "          The step records, params files and held halts, a directory per service, and the lock\n"
    "          \n"
    "          [default: /var/lib/updater/state]\n"
    "\n"
    "      --packages-dir <PACKAGES_DIR>\n"
    "          The packages, a directory per service with its versions and `current` and `previous`\n"
    "          \n"
    "          [default: /var/lib/hostkeeper/packages]\n"
    "\n"
    "      --facts-file <FACTS_FILE>\n"
    "          The host's facts file, which the daemon writes from the facts the coordinator sends: the host id, host group, platform and labels, for the services that read them\n"
    "          \n"
    "          [default: /var/lib/hostkeeper/facts.json]\n"
    "\n"
    "      --notify-systemd\n"
    "          Tell systemd the daemon is ready (`READY=1` on the notify socket systemd sets for a unit of `Type=notify`) once its boot work is over\n"
    "\n"
    "      --ready-file <READY_FILE>\n"
    "          Write this file, with the daemon's pid, once the boot work is over ([`ReadyFile`]): the readiness of a daemon under OpenRC, whose init script removes it before a start and waits for it after\n"
    "\n"
    "      --package-lock-wait-secs <PACKAGE_LOCK_WAIT_SECS>\n"
    "          The seconds a step of the repository installer waits at most for the host's package manager's lock, from 1 to 3600: apt's own wait (`DPkg::Lock::Timeout`) for an install, and a try every 2 seconds for `dpkg --purge` and `apt-mark`. A lock still held then defers the order (`package_manager_busy`), which halts nothing. It is also the maintenance look's bound: each run of the look's package manager that finds the lock held is tried again every 2 seconds for at most this long, and a lock still held then fails the look\n"
    "          \n"
    "          [default: 300]\n"
    "\n"
    "      --keep-versions <KEEP_VERSIONS>\n"
    "          How many versions of each service the host keeps besides `current`, `previous`, the one its pin names (`pins/<service>` beside the state directory) and the ones an unfinished update or force still uses, from 0 to 32: the newest, by the time each was staged. A prune after a confirmed switch deletes the rest, and none while an update is on trial\n"
    "          \n"
    "          [default: 4]\n"
    "\n"
    "      --launchd-unload-secs <LAUNCHD_UNLOAD_SECS>\n"
    "          The seconds (1 to 3600) a Mac's stop of a launchd job waits at most for launchd to unload it after `launchctl bootout`, so the next start bootstraps it; still loaded then fails it\n"
    "          \n"
    "          [default: 300]\n"
    "\n"
    "      --maintenance-linux-scope <MAINTENANCE_LINUX_SCOPE>\n"
    "          Which Linux updates the host reports due (`maintenance-v1`): `security`, the default, security updates and newer kernels; `all`, every update. It applies to a Linux host alone\n"
    "\n"
    "          Possible values:\n"
    "          - security: Security updates and newer kernels\n"
    "          - all:      Every update\n"
    "          \n"
    "          [default: security]\n"
    "\n"
    "      --heartbeat-secs <HEARTBEAT_SECS>\n"
    "          Seconds between two heartbeats while no order runs, at least 1; the end of an order is reported within a second\n"
    "          \n"
    "          [default: 15]\n"
    "\n"
    "  -h, --help\n"
    "          Print help (see a summary with '-h')\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper daemon`."""

comptime HELP_DAEMON_SHORT = (
    "Run the daemon: the one root process of the host\n"
    "\n"
    "Usage: hostkeeper daemon [OPTIONS]\n"
    "\n"
    "Options:\n"
    "      --config <CONFIG>\n"
    "          The daemon config: root-owned, not writable by group or others [default: /etc/hostkeeper/hostkeeper.toml]\n"
    "      --state-dir <STATE_DIR>\n"
    "          The step records, params files and held halts, a directory per service, and the lock [default: /var/lib/updater/state]\n"
    "      --packages-dir <PACKAGES_DIR>\n"
    "          The packages, a directory per service with its versions and `current` and `previous` [default: /var/lib/hostkeeper/packages]\n"
    "      --facts-file <FACTS_FILE>\n"
    "          The host's facts file, which the daemon writes from the facts the coordinator sends: the host id, host group, platform and labels, for the services that read them [default: /var/lib/hostkeeper/facts.json]\n"
    "      --notify-systemd\n"
    "          Tell systemd the daemon is ready (`READY=1` on the notify socket systemd sets for a unit of `Type=notify`) once its boot work is over\n"
    "      --ready-file <READY_FILE>\n"
    "          Write this file, with the daemon's pid, once the boot work is over ([`ReadyFile`]): the readiness of a daemon under OpenRC, whose init script removes it before a start and waits for it after\n"
    "      --package-lock-wait-secs <PACKAGE_LOCK_WAIT_SECS>\n"
    "          The seconds a step of the repository installer waits at most for the host's package manager's lock, from 1 to 3600: apt's own wait (`DPkg::Lock::Timeout`) for an install, and a try every 2 seconds for `dpkg --purge` and `apt-mark`. A lock still held then defers the order (`package_manager_busy`), which halts nothing. It is also the maintenance look's bound: each run of the look's package manager that finds the lock held is tried again every 2 seconds for at most this long, and a lock still held then fails the look [default: 300]\n"
    "      --keep-versions <KEEP_VERSIONS>\n"
    "          How many versions of each service the host keeps besides `current`, `previous`, the one its pin names (`pins/<service>` beside the state directory) and the ones an unfinished update or force still uses, from 0 to 32: the newest, by the time each was staged. A prune after a confirmed switch deletes the rest, and none while an update is on trial [default: 4]\n"
    "      --launchd-unload-secs <LAUNCHD_UNLOAD_SECS>\n"
    "          The seconds (1 to 3600) a Mac's stop of a launchd job waits at most for launchd to unload it after `launchctl bootout`, so the next start bootstraps it; still loaded then fails it [default: 300]\n"
    "      --maintenance-linux-scope <MAINTENANCE_LINUX_SCOPE>\n"
    "          Which Linux updates the host reports due (`maintenance-v1`): `security`, the default, security updates and newer kernels; `all`, every update. It applies to a Linux host alone [default: security] [possible values: security, all]\n"
    "      --heartbeat-secs <HEARTBEAT_SECS>\n"
    "          Seconds between two heartbeats while no order runs, at least 1; the end of an order is reported within a second [default: 15]\n"
    "  -h, --help\n"
    "          Print help (see more with '--help')\n"
)
"""The short help (`-h`) of `hostkeeper daemon`."""

comptime HELP_HOOK_LONG = (
    "Run a step of the maintenance hook: the OS work of a maintenance run, which the daemon runs as it runs a hook's step\n"
    "\n"
    "Usage: hostkeeper maintenance-hook [OPTIONS] --params <PARAMS> <STEP>\n"
    "\n"
    "Arguments:\n"
    "  <STEP>\n"
    "          The step to run\n"
    "\n"
    "          Possible values:\n"
    "          - prepare: Stage each kind while the host serves\n"
    "          - cutover: Apply each kind on the drained host, rebooting for a kind that needs it\n"
    "          - verify:  Check that each kind is applied\n"
    "\n"
    "Options:\n"
    "      --params <PARAMS>\n"
    "          The file of the run's parameters (the `maintain` order's fields as JSON), `-` for standard input\n"
    "\n"
    "      --package-lock-wait-secs <PACKAGE_LOCK_WAIT_SECS>\n"
    "          The seconds a package manager's program waits at most for the host's package manager's lock, from 1 to 3600, as the daemon's flag of the same name: on top of the deadline of each program the Linux install runs\n"
    "          \n"
    "          [default: 300]\n"
    "\n"
    "  -h, --help\n"
    "          Print help (see a summary with '-h')\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper maintenance-hook`."""

comptime HELP_HOOK_SHORT = (
    "Run a step of the maintenance hook: the OS work of a maintenance run, which the daemon runs as it runs a hook's step\n"
    "\n"
    "Usage: hostkeeper maintenance-hook [OPTIONS] --params <PARAMS> <STEP>\n"
    "\n"
    "Arguments:\n"
    "  <STEP>  The step to run [possible values: prepare, cutover, verify]\n"
    "\n"
    "Options:\n"
    "      --params <PARAMS>\n"
    "          The file of the run's parameters (the `maintain` order's fields as JSON), `-` for standard input\n"
    "      --package-lock-wait-secs <PACKAGE_LOCK_WAIT_SECS>\n"
    "          The seconds a package manager's program waits at most for the host's package manager's lock, from 1 to 3600, as the daemon's flag of the same name: on top of the deadline of each program the Linux install runs [default: 300]\n"
    "  -h, --help\n"
    "          Print help (see more with '--help')\n"
)
"""The short help (`-h`) of `hostkeeper maintenance-hook`."""

comptime HELP_ACTIVATE_LONG = (
    "Switch a service to a version the host keeps, with no fetch and no network: root's rollback with the coordinator down. Stop the daemon first\n"
    "\n"
    "Usage: hostkeeper activate [OPTIONS] --service <SERVICE> --version <VERSION>\n"
    "\n"
    "Options:\n"
    "      --config <CONFIG>\n"
    "          The daemon config, as the daemon is given it: root-owned, not writable by group or others\n"
    "          \n"
    "          [default: /etc/hostkeeper/hostkeeper.toml]\n"
    "\n"
    "      --state-dir <STATE_DIR>\n"
    "          The daemon's `--state-dir`: the step records and the lock. The pins are beside it\n"
    "          \n"
    "          [default: /var/lib/updater/state]\n"
    "\n"
    "      --packages-dir <PACKAGES_DIR>\n"
    "          The daemon's `--packages-dir`: the versions the host keeps\n"
    "          \n"
    "          [default: /var/lib/hostkeeper/packages]\n"
    "\n"
    "      --service <SERVICE>\n"
    "          The service to switch\n"
    "\n"
    "      --version <VERSION>\n"
    "          The version to switch it to: one the host keeps whole\n"
    "\n"
    "      --pin\n"
    "          Pin the service at the version first, so the daemon holds the coordinator's orders for it\n"
    "\n"
    "  -h, --help\n"
    "          Print help\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper activate`."""

comptime HELP_ACTIVATE_SHORT = (
    "Switch a service to a version the host keeps, with no fetch and no network: root's rollback with the coordinator down. Stop the daemon first\n"
    "\n"
    "Usage: hostkeeper activate [OPTIONS] --service <SERVICE> --version <VERSION>\n"
    "\n"
    "Options:\n"
    "      --config <CONFIG>              The daemon config, as the daemon is given it: root-owned, not writable by group or others [default: /etc/hostkeeper/hostkeeper.toml]\n"
    "      --state-dir <STATE_DIR>        The daemon's `--state-dir`: the step records and the lock. The pins are beside it [default: /var/lib/updater/state]\n"
    "      --packages-dir <PACKAGES_DIR>  The daemon's `--packages-dir`: the versions the host keeps [default: /var/lib/hostkeeper/packages]\n"
    "      --service <SERVICE>            The service to switch\n"
    "      --version <VERSION>            The version to switch it to: one the host keeps whole\n"
    "      --pin                          Pin the service at the version first, so the daemon holds the coordinator's orders for it\n"
    "  -h, --help                         Print help\n"
)
"""The short help (`-h`) of `hostkeeper activate`."""

comptime HELP_PIN_LONG = (
    "Pin a service at a version the host keeps: the daemon holds the coordinator's orders for it until `unpin`, or a coordinator force to that version\n"
    "\n"
    "Usage: hostkeeper pin [OPTIONS] --service <SERVICE> --version <VERSION>\n"
    "\n"
    "Options:\n"
    "      --state-dir <STATE_DIR>\n"
    "          The daemon's `--state-dir`. The pins are beside it\n"
    "          \n"
    "          [default: /var/lib/updater/state]\n"
    "\n"
    "      --packages-dir <PACKAGES_DIR>\n"
    "          The daemon's `--packages-dir`: the versions the host keeps\n"
    "          \n"
    "          [default: /var/lib/hostkeeper/packages]\n"
    "\n"
    "      --service <SERVICE>\n"
    "          The service to pin\n"
    "\n"
    "      --version <VERSION>\n"
    "          The version to pin it at: one the host keeps whole\n"
    "\n"
    "  -h, --help\n"
    "          Print help\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper pin`."""

comptime HELP_PIN_SHORT = (
    "Pin a service at a version the host keeps: the daemon holds the coordinator's orders for it until `unpin`, or a coordinator force to that version\n"
    "\n"
    "Usage: hostkeeper pin [OPTIONS] --service <SERVICE> --version <VERSION>\n"
    "\n"
    "Options:\n"
    "      --state-dir <STATE_DIR>        The daemon's `--state-dir`. The pins are beside it [default: /var/lib/updater/state]\n"
    "      --packages-dir <PACKAGES_DIR>  The daemon's `--packages-dir`: the versions the host keeps [default: /var/lib/hostkeeper/packages]\n"
    "      --service <SERVICE>            The service to pin\n"
    "      --version <VERSION>            The version to pin it at: one the host keeps whole\n"
    "  -h, --help                         Print help\n"
)
"""The short help (`-h`) of `hostkeeper pin`."""

comptime HELP_UNPIN_LONG = (
    "Remove a service's pin: the daemon follows the coordinator again\n"
    "\n"
    "Usage: hostkeeper unpin [OPTIONS] --service <SERVICE>\n"
    "\n"
    "Options:\n"
    "      --state-dir <STATE_DIR>\n"
    "          The daemon's `--state-dir`. The pins are beside it\n"
    "          \n"
    "          [default: /var/lib/updater/state]\n"
    "\n"
    "      --service <SERVICE>\n"
    "          The service to unpin\n"
    "\n"
    "  -h, --help\n"
    "          Print help\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper unpin`."""

comptime HELP_UNPIN_SHORT = (
    "Remove a service's pin: the daemon follows the coordinator again\n"
    "\n"
    "Usage: hostkeeper unpin [OPTIONS] --service <SERVICE>\n"
    "\n"
    "Options:\n"
    "      --state-dir <STATE_DIR>  The daemon's `--state-dir`. The pins are beside it [default: /var/lib/updater/state]\n"
    "      --service <SERVICE>      The service to unpin\n"
    "  -h, --help                   Print help\n"
)
"""The short help (`-h`) of `hostkeeper unpin`."""

comptime HELP_RENEW_LONG = (
    "Ask the daemon to renew the host's certificate now, for the key it holds, as it does at the middle of the certificate's validity: no new key and no approval\n"
    "\n"
    "Usage: hostkeeper renew [OPTIONS]\n"
    "\n"
    "Options:\n"
    "      --pki-dir <PKI_DIR>\n"
    "          The daemon's pki directory: the host's key and certificate generations\n"
    "          \n"
    "          [default: /etc/updater/pki]\n"
    "\n"
    "  -h, --help\n"
    "          Print help\n"
)
"""The long help (`--help`, `help <command>`) of `hostkeeper renew`."""

comptime HELP_RENEW_SHORT = (
    "Ask the daemon to renew the host's certificate now, for the key it holds, as it does at the middle of the certificate's validity: no new key and no approval\n"
    "\n"
    "Usage: hostkeeper renew [OPTIONS]\n"
    "\n"
    "Options:\n"
    "      --pki-dir <PKI_DIR>  The daemon's pki directory: the host's key and certificate generations [default: /etc/updater/pki]\n"
    "  -h, --help               Print help\n"
)
"""The short help (`-h`) of `hostkeeper renew`."""

def help_of(path: List[String], long: Bool) -> String:
    """The help of the command `path` names: `[]` the program, `["daemon"]`, `["maintenance-hook"]`, `["activate"]`, `["pin"]`,
    `["unpin"]` or `["renew"]`; `long` for `--help` and `help <command>`, else `-h`. A path that names no command is the
    program's (`help help` prints the program's help)."""
    var name = String()
    if len(path) > 0:
        name = path[len(path) - 1].copy()
    if name == "daemon":
        return String(HELP_DAEMON_LONG) if long else String(HELP_DAEMON_SHORT)
    if name == "maintenance-hook":
        return String(HELP_HOOK_LONG) if long else String(HELP_HOOK_SHORT)
    if name == "activate":
        return String(HELP_ACTIVATE_LONG) if long else String(HELP_ACTIVATE_SHORT)
    if name == "pin":
        return String(HELP_PIN_LONG) if long else String(HELP_PIN_SHORT)
    if name == "unpin":
        return String(HELP_UNPIN_LONG) if long else String(HELP_UNPIN_SHORT)
    if name == "renew":
        return String(HELP_RENEW_LONG) if long else String(HELP_RENEW_SHORT)
    return String(HELP_TOP_LONG) if long else String(HELP_TOP_SHORT)


def version_line() -> String:
    """What `hostkeeper --version` prints: the program's name, a space, the version and a newline."""
    return String(PROGRAM) + " " + version() + "\n"
