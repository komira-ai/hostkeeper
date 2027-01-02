# =============================================================================
# lanes.mojo -- the lane sizes of the coordinator, and the line `serve` prints once its listeners are bound.
# =============================================================================
#
# The port of `Bound` and `start_line` of crates/hostkeeper-coordinator/src/config_bound.rs, with the lane sizes of docs/design/mojo-hostkeeper.md
# section 3.2 appended: every thread of the program belongs to one lane, each lane has a fixed size set at the start, and the sizes are written on the
# start line, where the gates read them by key (crates/hostkeeper-contract/tests/coordinator_wire/support/coordinator.rs,
# crates/hostkeeper-privileged/tests/support/pair.rs).
#
#   workers   the connection lane: the worker threads that serve connections (the CPUs the process may use, `host_probe.service_worker_count()`)
#   accept    one accept thread per listener: the heartbeat and the private listener, +1 with `--lan-listen`, +1 with `--health-listen`
#   streams   the upgraded streams: `--console-max-sessions`, plus `--ssh-max-tunnels` when `--ssh-ca-secret-file` is given
#   store     the database's sessions: `--database-pool`
#   instance  the instance beat's thread, jobs the periodic jobs' thread, file the reload thread: one each, constants of the release
#
# The line: `hostkeeper-coordinator <version> heartbeat=<hb> control=<ctl>[ lan=<lan>][ health=<health>] workers=<w> accept=<a> streams=<s> store=<n>
# instance=1 jobs=1 file=1`.
#
# Differences from the Rust, stated:
#   * The Rust line ends at the last address; the lane words after it are this port's (design section 3.2), in this one order.
#   * `version` is given, not read from the build (the Rust reads `CARGO_PKG_VERSION`): it is the version without `+commit`, as the Rust line has it.
#   * The addresses of a `Bound` are text, as Rust's `SocketAddr` Display writes them (`192.0.2.4:5`, `[::1]:5`), because the listeners are bound by a
#     module that reads the address back from the socket.
#   * `Lanes.of_sizes` takes the six values `Lanes.of` reads from the flags as plain arguments, and `Lanes.of` is its thin wrapper over a `ServeFlags`.
# =============================================================================

from hostkeeper_config._text import same_optional
from hostkeeper_coordinator.flags import ServeFlags

comptime INSTANCE_LANE: Int = 1
"""The instance beat's lane: one thread."""
comptime JOBS_LANE: Int = 1
"""The periodic jobs' lane: one thread."""
comptime FILE_LANE: Int = 1
"""The reload lane: one thread."""


struct Lanes(Copyable, Equatable, Movable):
    """The size of each lane of the program, fixed at the start."""

    var workers: Int
    """The connection lane's threads."""
    var accept: Int
    """The accept threads: one per listener."""
    var streams: Int
    """The upgraded streams' threads."""
    var store: Int
    """The database's sessions."""
    var instance: Int
    """The instance beat's threads."""
    var jobs: Int
    """The periodic jobs' threads."""
    var file: Int
    """The reload thread."""

    def __init__(
        out self,
        workers: Int,
        accept: Int,
        streams: Int,
        store: Int,
        instance: Int = INSTANCE_LANE,
        jobs: Int = JOBS_LANE,
        file: Int = FILE_LANE,
    ):
        self.workers = workers
        self.accept = accept
        self.streams = streams
        self.store = store
        self.instance = instance
        self.jobs = jobs
        self.file = file

    @staticmethod
    def of_sizes(
        database_pool: Int,
        console_max_sessions: Int,
        ssh_max_tunnels: Int,
        ssh_given: Bool,
        lan: Bool,
        health: Bool,
        workers: Int,
    ) -> Lanes:
        """The lanes of a start with `workers` connection threads, `--database-pool` sessions, `--console-max-sessions` console streams and, when
        `--ssh-ca-secret-file` is given (`ssh_given`), `--ssh-max-tunnels` tunnels beside them; `lan` and `health` say whether `--lan-listen` and
        `--health-listen` are given."""
        var accept = 2
        if lan:
            accept += 1
        if health:
            accept += 1
        var streams = console_max_sessions
        if ssh_given:
            streams += ssh_max_tunnels
        return Lanes(workers, accept, streams, database_pool)

    @staticmethod
    def of(flags: ServeFlags, workers: Int) -> Lanes:
        """The lanes of a start with the flags `flags` and `workers` connection threads."""
        return Lanes.of_sizes(
            flags.database_pool,
            flags.console_max_sessions,
            flags.ssh_max_tunnels,
            Bool(flags.ssh_ca_secret_file),
            Bool(flags.lan_listen),
            Bool(flags.health_listen),
            workers,
        )

    def words(self) -> String:
        """The lane sizes as the start line writes them, in this order, one space between."""
        return (
            "workers="
            + String(self.workers)
            + " accept="
            + String(self.accept)
            + " streams="
            + String(self.streams)
            + " store="
            + String(self.store)
            + " instance="
            + String(self.instance)
            + " jobs="
            + String(self.jobs)
            + " file="
            + String(self.file)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.workers == other.workers
            and self.accept == other.accept
            and self.streams == other.streams
            and self.store == other.store
            and self.instance == other.instance
            and self.jobs == other.jobs
            and self.file == other.file
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Bound(Copyable, Equatable, Movable):
    """Where the listeners are bound, as socket address text."""

    var heartbeat: String
    """The heartbeat listener."""
    var control: String
    """The private listener."""
    var lan: Optional[String]
    """The LAN listener, with `--lan-listen`."""
    var health: Optional[String]
    """The health listener, with `--health-listen`."""

    def __init__(out self, heartbeat: String, control: String, lan: Optional[String], health: Optional[String]):
        self.heartbeat = heartbeat.copy()
        self.control = control.copy()
        self.lan = lan.copy()
        self.health = health.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.heartbeat == other.heartbeat
            and self.control == other.control
            and same_optional(self.lan, other.lan)
            and same_optional(self.health, other.health)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def start_line(version: String, bound: Bound, lanes: Lanes) -> String:
    """The line `serve` prints once its listeners are bound: the version (without `+commit`), where each listener is (`lan=` with `--lan-listen` only,
    after `control=`; `health=` with `--health-listen` only, last), then the lane sizes."""
    var line = "hostkeeper-coordinator " + version + " heartbeat=" + bound.heartbeat + " control=" + bound.control
    if bound.lan:
        line += " lan=" + bound.lan.value()
    if bound.health:
        line += " health=" + bound.health.value()
    return line + " " + lanes.words()
