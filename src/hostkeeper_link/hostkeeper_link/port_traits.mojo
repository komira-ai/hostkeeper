# =============================================================================
# port_traits.mojo -- the ports of the loop: everything it talks to, each a trait
# the daemon implements over the real thing and `fakes` over a fake.
# =============================================================================
#
# The port of the traits of crates/hostkeeper-link/src/ports.rs (and `Lookup` of
# reach.rs). `ClockSleeper` is the one the crate implements itself, because it
# needs nothing of the daemon; `SystemUnixClock` is the wall clock of the host.
#
# Deviations from the Rust:
#   - A port is a trait used as a type parameter, not a boxed trait object. The loop
#     takes ONE type, `LoopPorts`, which a daemon's (and a test's) bundle of ports
#     conforms to: the Rust `Ports` struct has a dozen boxed ports and Mojo has no
#     dynamic objects. Its methods are pairwise distinct for that reason, so a
#     RepositorySink's `present` is `repositories_present` and a FactsSink's is
#     `facts_present`, and the sinks' `report`/`apply` carry the name of what they
#     report and apply. `OrderSink` is not in the bundle: only a `Dispatch` runs it
#     (`order_job.run_job`).
#   - `Log` and `OrderSink` are in `ports` (imported here), because `order_job`
#     imports them and this module imports `order_job`.
#   - The ports of the host's work that a Rust daemon wires as `Option<Box<dyn ..>>`
#     (`RepositorySink`, `FactsSink`) say whether they hold anything by `repositories_present`
#     and `facts_present`; a loop with none announces and sends nothing of it.
#   - `Dispatch.start` takes the job as data (`OrderJob`), not a closure; the thread
#     dispatch of ports.rs is a later step's (H20).
#   - A mutating port takes `mut self`, a reading port `self`.
#   - `SockAddr4` is Rust's `SocketAddr`, holding an `IpAddr` of either family.
#
# Not ported: the ports of the cut modules (BMC, serial console, Remote Login probe,
# Full Disk Access, operator keys, SSH, maintenance, prerequisites, host health;
# step H18, design section 4).
# =============================================================================

from clock import now_unix_ms
from hostkeeper_config import ServiceName
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import IoError
from hostkeeper_steps.clock import StepClock

from hostkeeper_link.beat import Heartbeat, Renewal, TrustedRootFacts
from hostkeeper_link.host_facts import PushedFacts
from hostkeeper_link.order import OrderRef, Reply
from hostkeeper_link.order_job import OrderJob
from hostkeeper_link.ports import (
    BeatOutcome,
    CertState,
    ClientIdentity,
    HeldHalt,
    LinkError,
    Log,
    Observation,
    OrderSink,
    RecordedService,
    StopFlag,
    Tick,
)
from hostkeeper_link.repositories import PushedSet, RepositoriesReport


trait CoordinatorLink(Deinitable, Movable):
    """The coordinator, as the loop reaches it. `heartbeat` is the one outbound call the loop makes."""

    def heartbeat(mut self, identity: ClientIdentity, beat: Heartbeat) raises LinkError -> Reply:
        """Sends `beat` with the client certificate and key of `identity`, and returns the reply. Raises when the coordinator
        could not be reached, refused the heartbeat, or answered with something that is not a reply."""
        ...


trait CertSource(Deinitable, Movable):
    """The host's client certificate and key, read again at every heartbeat (design 10: the files under the `current` link of
    the pki directory, which enrollment writes)."""

    def current(mut self) -> CertState:
        ...


trait RenewalSource(Deinitable, Movable):
    """What the enrollment loop last said of the host's certificate, read at every heartbeat."""

    def renewal(mut self) -> Renewal:
        ...


trait TrustedRootSource(Deinitable, Movable):
    """The Sigstore trusted root the daemon checks packages with, read at every heartbeat; none from a store that keeps no
    root."""

    def trusted_root(mut self) -> Optional[TrustedRootFacts]:
        ...


trait ServiceRecords(Deinitable, Movable):
    """The services installed on the host, from their step records: never a list of names from a file or from the
    configuration."""

    def installed(mut self) raises IoError -> List[RecordedService]:
        """Every service installed. Raises when the step records cannot be read; the loop then sends no heartbeat."""
        ...

    def acknowledged(mut self, service: ServiceName, order: OrderRef) raises IoError:
        """The coordinator acknowledged the verdict of `order` of `service`: a record that keeps it to report stops keeping
        it, so that no later start sends it again. Records that keep no verdict to report do nothing. Raises when the record
        could not be written; the loop logs it, and the verdict is sent again after the next restart."""
        ...


trait ServiceObserver(Deinitable, Movable):
    """The service observer: liveness, version and health, observed and not reported by the service."""

    def observe(mut self, service: ServiceName) -> Observation:
        ...


trait Dispatch(Deinitable, Movable):
    """Starts a job on a worker of its own. A job that is dropped without running is an order that ended with no verdict, and
    the dispatcher says so with `OrderJob.abandon`."""

    def start(mut self, var job: OrderJob):
        ...


trait HeldHalts(Deinitable, Movable):
    """The halts the daemon holds, each under the halt generation persisted beside the step records while the halt stands
    (design 10, "Held halt generation"), shared with the executor and `clear_halt`."""

    def heard(mut self, service: ServiceName, before: Optional[UInt64], generation: UInt64) raises IoError:
        """A reply named `generation` as the halt generation of `service`, and the reply before it named `before` (0 when it
        named none; none for the first reply since the loop started): a halt the daemon holds under no generation yet is held
        under `before`, or lifted when `generation` is above it; one held under a smaller generation is lifted; a service that
        holds no halt keeps no generation. Raises when the store does not take it; the loop logs it and the next reply tries
        again."""
        ...

    def holding(mut self, service: ServiceName) -> Optional[HeldHalt]:
        """The halt the daemon holds of `service` now, which every heartbeat reports; none while it holds none, or cannot
        tell."""
        ...


trait RepositorySink(Deinitable, Movable):
    """The host's repository configuration, which the coordinator's pushed sets replace (`repositories-v1`). A daemon that has
    one announces the feature; one that has none (a Mac) announces nothing of repositories and applies nothing: its
    `repositories_present` is false."""

    def repositories_present(self) -> Bool:
        """Whether the host has a repository configuration to manage."""
        ...

    def report_repositories(mut self) -> RepositoriesReport:
        """What the configuration holds, and the last set it refused: sent in every heartbeat."""
        ...

    def apply_repositories(mut self, set: PushedSet):
        """Takes `set` as the host's whole configuration when it passes the sink's checks, or keeps what it has. It says
        nothing back: the next report does."""
        ...

    def installers(mut self) -> List[String]:
        """The installers the host can run now, by name: what the heartbeat lists in place of the list given at start, since a
        set applied may add one."""
        ...


trait FactsSink(Deinitable, Movable):
    """The host's facts file, which the coordinator's facts replace (`facts-v1`). A daemon that has one announces the feature
    and reports the generation the file holds: its `facts_present` is true."""

    def facts_present(self) -> Bool:
        """Whether the host has a facts file."""
        ...

    def generation(mut self) -> Optional[UInt64]:
        """The generation of the facts the file holds, as the sink last wrote them or found them already written; none until
        then. Sent in every heartbeat."""
        ...

    def apply_facts(mut self, facts: PushedFacts) -> Bool:
        """Makes the file hold `facts`, writing it only when its content changes. True when the file holds them now; false
        when it could not be written (the sink says why in its log), and the generation it reports is the one before."""
        ...


trait UnixClock(Copyable, Deinitable, Movable):
    """Unix seconds, for the retry time of a deferral, which must outlive a restart and so cannot be a monotonic reading."""

    def unix_secs(self) -> UInt64:
        ...


trait Sleeper(Deinitable, Movable):
    """The wait between two heartbeats."""

    def sleep(mut self, secs: UInt64) -> Tick:
        """Waits `secs` seconds, and says what the loop does next."""
        ...


trait BeatObserver(Deinitable, Movable):
    """What the loop's `run` gives each heartbeat's outcome to (the `FnMut(&BeatOutcome)` of the Rust)."""

    def seen(mut self, outcome: BeatOutcome):
        ...


struct SockAddr4(Copyable, Equatable, Movable, Writable):
    """A socket address: an IP address of either family and a port, written as Rust's `SocketAddr` is (`192.0.2.4:443`,
    `[::1]:443`). An IPv6 address is representable, and refused only at dial."""

    var ip: IpAddr
    var port: UInt16

    def __init__(out self, var ip: IpAddr, port: UInt16):
        self.ip = ip^
        self.port = port

    def __eq__(self, other: Self) -> Bool:
        return self.ip == other.ip and self.port == other.port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.ip.is_v4():
            writer.write(self.ip, ":", self.port)
        else:
            writer.write("[", self.ip, "]:", self.port)


trait Lookup(Deinitable, Movable):
    """Where an address comes from for a name: the system's resolver in production, a fake in tests."""

    def lookup(mut self, host: String, port: UInt16) raises IoError -> List[SockAddr4]:
        """The addresses `host` looks up to, each with `port`. Raises when the name cannot be looked up."""
        ...


trait LoopPorts(
    CertSource,
    CoordinatorLink,
    Dispatch,
    FactsSink,
    HeldHalts,
    Log,
    RenewalSource,
    RepositorySink,
    ServiceObserver,
    ServiceRecords,
    TrustedRootSource,
    UnixClock,
    Copyable,
    Deinitable,
    Movable,
):
    """Everything the heartbeat loop talks to, as one type: a bundle that conforms to every port of the loop. The method names
    of the ports are pairwise distinct, so one struct can conform to all of them. The executor (`OrderSink`) is not in it."""

    pass


struct ClockSleeper[C: StepClock](Sleeper, Movable):
    """The production sleeper: waits on the monotonic clock of `hostkeeper_steps`, and stops the loop when its flag is set by
    the end of the wait."""

    var _clock: Self.C
    var _stop: StopFlag

    def __init__(out self, var clock: Self.C, stop: StopFlag):
        self._clock = clock^
        self._stop = stop.copy()

    def sleep(mut self, secs: UInt64) -> Tick:
        self._clock.sleep_secs(secs)
        if self._stop.is_stopped():
            return Tick.STOP
        return Tick.BEAT


struct SystemUnixClock(UnixClock, Copyable, Movable):
    """The host's wall clock, in unix seconds."""

    def __init__(out self):
        pass

    def unix_secs(self) -> UInt64:
        var ms = Int(now_unix_ms())
        if ms < 0:
            return 0
        return UInt64(ms // 1000)
