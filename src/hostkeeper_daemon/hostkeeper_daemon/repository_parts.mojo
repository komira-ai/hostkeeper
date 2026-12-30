# =============================================================================
# repository_parts.mojo -- the fields of the repository installer in the daemon: what its steps work with.
# =============================================================================
#
# The fields of the Rust `Repository` struct of crates/hostkeeper-daemon/src/repository.rs (lines 296 to 321). Mojo cannot
# spread one struct's methods over files, and `repository_stage` would import `repository`, which imports it: so the fields are
# this leaf, the bodies of the methods are the free functions of `repository_stage`, `repository_switch` and `repository_adopt`
# over a `RepositoryParts`, and `repository` holds one and forwards to them.
#
# Deviations from the Rust:
#   * The Rust holds `Arc<dyn Trait>`s; here each port is the type of the daemon's ports `P` (a handle: copies share state), and
#     `ports` is the `RepositoryPorts` value, whose entries and mirror are handles too.
#   * `repaired` is the `Repaired` handle of `repository_ports` (the Rust `Arc<Mutex<BTreeMap<String, Drift>>>`), `tool_runs`
#     the `RunCounter` of `hostkeeper_install` (the Rust `Arc<AtomicU64>`) and `log` the daemon's `AlertSink` (the Rust
#     `Arc<dyn Fn(&str)>`).
# =============================================================================

from hostkeeper_install.repository_launcher import RunCounter
from hostkeeper_placed.roots import Roots

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_ports import Repaired, RepositoryPorts


struct RepositoryParts[P: DaemonPorts](Copyable, Movable):
    """What the repository installer works with in the daemon: the step launcher, the repository ports, the package store, the
    clock, where the placement is, the counters and the log. A value of handles: a copy shares what it holds."""

    var launcher: Self.P.Launcher
    """Runs each tool of the installer as a transient unit of the service."""
    var ports: RepositoryPorts
    """The host's repository entries, the packages directory, the work directories, the installer lock and the mirror."""
    var packages: Self.P.Fetch
    """The daemon's package store, which fetches a `macos-pkg` entry's `.pkg` by its pin."""
    var clock: Self.P.Clock
    """The daemon's clock: a wait for the package manager's lock sleeps on it."""
    var roots: Roots
    """The directories of `placed.json` and the links."""
    var fs: Self.P.Files
    """The filesystem the placement goes through."""
    var units: Self.P.Units
    """The service manager."""
    var max_package_bytes: UInt64
    """The daemon's `max_package_bytes`."""
    var repaired: Repaired
    """The drift each service's last `activate` found and repaired, until its update's verdict takes it."""
    var tool_runs: RunCounter
    """The counter that numbers every tool run's unit, shared by all of the daemon's steps and heartbeat reads."""
    var log: AlertSink
    """Where the daemon's log lines go: a stage's failure is said there with its detail (`ALERT_STAGE_FAILED`), which the
    order's verdict does not carry."""

    def __init__(
        out self,
        var launcher: Self.P.Launcher,
        var ports: RepositoryPorts,
        var packages: Self.P.Fetch,
        var clock: Self.P.Clock,
        var roots: Roots,
        var fs: Self.P.Files,
        var units: Self.P.Units,
        max_package_bytes: UInt64,
        var repaired: Repaired,
        var tool_runs: RunCounter,
        var log: AlertSink,
    ):
        self.launcher = launcher^
        self.ports = ports^
        self.packages = packages^
        self.clock = clock^
        self.roots = roots^
        self.fs = fs^
        self.units = units^
        self.max_package_bytes = max_package_bytes
        self.repaired = repaired^
        self.tool_runs = tool_runs^
        self.log = log^
