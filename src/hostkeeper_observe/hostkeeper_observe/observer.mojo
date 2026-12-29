# =============================================================================
# observer.mojo -- the observer: one consistent snapshot of a service from the service manager, the running process and the
# health URL (design section 5.8). Pure logic over the ports; it never sleeps, takes no lock of the daemon's and writes
# nothing but its own digest cache.
# =============================================================================
#
# The port of `Observer` of crates/hostkeeper-observe/src/observe.rs. One round, in order:
#
# 1. No `current`: `absent`, and nothing is asked. No `[units] run`, and no units given for the service (`with_run_of`):
#    `unmonitored`; the service manager and the process are not asked, and a health URL, if the manifest has one, is probed once
#    (a `{port}` in it has no instance to be filled from, and is `url_invalid`). A service whose manifest runs no unit but that
#    was given units is observed through those, as if its manifest named them (the daemon's own service, whose job the host's
#    installer places, not its package).
# 2. Read every run unit. Every one not found: `absent`. Any activating or deactivating: `transitioning`, even beside an active
#    unit (a hand-over under way is reported as one). Else any active: `live` (a standby instance that is inactive by design
#    does not make a live service stopped). Else `stopped`.
# 3. Live only, the version: from the step record, always. The main process of the first active unit is identified (pid, start
#    time), its executable's digest taken (or found in the cache under pid, start time, size and modification time), and the
#    process identified again; if the two identities differ (a restart, or the pid reused) the version part is discarded as
#    `unknown`. A digest equal to the sealed one confirms the version; a different one is `version_mismatch` (a wrapper, or a
#    binary that is not the release's). No main process, no recorded version: `unknown`. No sealed digest, or the check
#    switched off: the recorded version, unconfirmed. The digest never names a version.
# 4. Live only, the health: one probe per active run instance, `{port}` filled from the number after the instance's `@`; healthy
#    only if every probe answers 2xx. The first probe that does not, in run order, gives the reason and, when it answered, the
#    first bytes of its body (`Observation.health_body`).
# 5. Read every run unit again. If any unit's activity or main pid changed, the round is discarded as `unobserved`.
#
# The restarts of each run unit are those of the last read of the unit set that succeeded, even in a round discarded after it: a
# unit in a restart loop changes its main pid between the two reads, and its count must still reach the heartbeat.
#
# Any port error makes the round `unobserved` with a reason (`manager_error`, `proc_error`, `health_error`); it is never read as
# absent, stopped or unhealthy. The one exception is a health URL of an active unit that does not answer: the service is up and
# not answering, which is `unhealthy` with `unreachable`.
#
# Deviations from the Rust: `Ports`, the struct of four boxes, is the four type parameters; an `Observer` is a handle (a copy
# shares the digest cache, which is kept under a spin lock) and `with_run_of` gives a copy that holds the entry, where Rust's
# takes and returns the observer; the discarded round is the typed error `_Discard`, raised where Rust returns `Err`; the digest
# cache and the run units given hold one entry per service, found by a scan (a daemon has few services).
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_config._text import same_optional
from hostkeeper_config.names import UnitName

from hostkeeper_steps._text import trim, trim_end, utf8_lossy

from hostkeeper_observe.error import ObserveError
from hostkeeper_observe.limits import Digest, MAX_HEALTH_BODY, debug_u32, floor_boundary, hex_digest, same_digest
from hostkeeper_observe.observe import (
    PORT_PLACEHOLDER,
    HealthView,
    Observation,
    ObserveOptions,
    RunUnitRestarts,
    ServiceInput,
    ServiceState,
    UnhealthyReason,
    UnobservedReason,
    VersionView,
)
from hostkeeper_observe.ports import (
    ActiveState,
    Deadline,
    ExeStat,
    ExpectedExe,
    HealthClient,
    ProcessIdentity,
    ProcessProbe,
    ServiceManager,
    UnitState,
)
from hostkeeper_observe.url import HealthUrl


struct _Discard(Copyable, Movable, Writable):
    """Why a round was discarded: the error of the functions of a round."""

    var reason: UnobservedReason
    """The reason."""
    var detail: String
    """What failed."""

    def __init__(out self, reason: UnobservedReason, detail: String):
        self.reason = reason
        self.detail = detail.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.detail)


struct _Found(Copyable, Movable):
    """What a round that was not discarded found."""

    var state: ServiceState
    """The state."""
    var version: VersionView
    """The version view."""
    var health: HealthView
    """The health view."""
    var body: Optional[String]
    """The body of the first failing probe's answer."""

    def __init__(out self, state: ServiceState, version: VersionView, health: HealthView, body: Optional[String]):
        self.state = state.copy()
        self.version = version.copy()
        self.health = health.copy()
        self.body = body.copy()


struct _Failure(Copyable, Movable):
    """Why one probe was not healthy, and the body of its answer when it gave one."""

    var reason: UnhealthyReason
    """The reason."""
    var body: Optional[String]
    """The body, as `Observation.health_body` holds it."""

    def __init__(out self, reason: UnhealthyReason, body: Optional[String]):
        self.reason = reason
        self.body = body.copy()


struct _ExeKey(Copyable, Equatable, Movable):
    """What a digest in the cache was taken of."""

    var identity: ProcessIdentity
    """The process."""
    var stat: ExeStat
    """Its executable's size and modification time."""

    def __init__(out self, identity: ProcessIdentity, stat: ExeStat):
        self.identity = identity
        self.stat = stat

    def __eq__(self, other: Self) -> Bool:
        return self.identity == other.identity and self.stat == other.stat

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Cached(Copyable, Movable):
    """The digest of one service's last confirmed main executable and what it was taken of."""

    var service: String
    """The service."""
    var key: _ExeKey
    """What the digest was taken of."""
    var digest: Digest
    """The digest."""

    def __init__(out self, service: String, key: _ExeKey, digest: Digest):
        self.service = service.copy()
        self.key = key.copy()
        self.digest = digest.copy()


struct _Cache(Movable):
    """The digest cache of an observer, shared by its copies."""

    var lock: SpinMutex
    """Guards `entries`."""
    var entries: List[_Cached]
    """One entry per service."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.entries = List[_Cached]()


struct _RunOf(Copyable, Movable):
    """The units a service runs as when its manifest's `[units] run` names none."""

    var service: String
    """The service."""
    var units: List[String]
    """Its units."""

    def __init__(out self, service: String, units: List[String]):
        self.service = service.copy()
        self.units = units.copy()


def _body_text(body: List[UInt8]) -> Optional[String]:
    """The first bytes of a body as `Observation.health_body` holds them: invalid UTF-8 replaced, every control character a
    space, white space trimmed, at most `MAX_HEALTH_BODY` bytes cut at a character's boundary."""
    var lossy = utf8_lossy(Span(body))
    var bytes = lossy.as_bytes()
    var spaced = List[UInt8]()
    var i = 0
    while i < len(bytes):
        var b = bytes[i]
        if b < 0x20 or b == 0x7F:
            spaced.append(UInt8(0x20))
        elif b == 0xC2 and i + 1 < len(bytes) and bytes[i + 1] >= 0x80 and bytes[i + 1] <= 0x9F:
            spaced.append(UInt8(0x20))
            i += 1
        else:
            spaced.append(b)
        i += 1
    var text = trim(String(unsafe_from_utf8=Span(spaced)))
    var cut = text.as_bytes()
    var at = floor_boundary(cut, MAX_HEALTH_BODY)
    var kept = trim_end(String(unsafe_from_utf8=cut[0:at]))
    if kept.byte_length() == 0:
        return None
    return Optional[String](kept)


def _instance_port(service: String, unit: String) -> Optional[UInt16]:
    """The port of `service`'s instance `unit`: the digits after its `@`, before the unit type's suffix, 1 to 65535, read by
    the same rule the manifest loader checks `{port}` with."""
    try:
        return UnitName.of(service, unit, False).port()
    except:
        return None


def _aggregate(units: List[UnitState]) -> ServiceState:
    """The state of a run set from one read of its units (never empty)."""
    var all_not_found = True
    var moving = False
    var active = False
    for i in range(len(units)):
        var a = units[i].active
        if a != ActiveState.NOT_FOUND:
            all_not_found = False
        if a == ActiveState.ACTIVATING or a == ActiveState.DEACTIVATING:
            moving = True
        if a == ActiveState.ACTIVE:
            active = True
    if all_not_found:
        return ServiceState.absent()
    if moving:
        return ServiceState.transitioning()
    if active:
        return ServiceState.live()
    return ServiceState.stopped()


def _judge(status: UInt16) -> Optional[UnhealthyReason]:
    """What a status code says of health: none for 2xx."""
    if status >= 200 and status <= 299:
        return None
    if status >= 300 and status <= 399:
        return Optional[UnhealthyReason](UnhealthyReason.REDIRECT)
    return Optional[UnhealthyReason](UnhealthyReason.STATUS_NON_2XX)


def _judged(first_failure: Optional[_Failure]) -> _Found:
    """The health view of a probe set's first failure and its body: healthy when there is none. The state and version of the
    result are placeholders the caller does not read."""
    if first_failure:
        var failure = first_failure.value().copy()
        return _Found(ServiceState.live(), VersionView.not_live(), HealthView.unhealthy(failure.reason), failure.body.copy())
    return _Found(ServiceState.live(), VersionView.not_live(), HealthView.healthy(), None)


struct Observer[M: ServiceManager, P: ProcessProbe, H: HealthClient, E: ExpectedExe](Copyable, Movable):
    """Observes services; one per daemon, shared by every caller (copies share the digest cache)."""

    var manager: Self.M
    """The service manager."""
    var process: Self.P
    """The process table."""
    var health: Self.H
    """The health probe."""
    var expected: Self.E
    """The sealed executable digests."""
    var options: ObserveOptions
    """What the observer is allowed to do."""
    var cache: ArcPointer[_Cache]
    """Per service, the digest of its last confirmed main executable and what it was taken of."""
    var run_of: List[_RunOf]
    """Per service, the units it runs as when its manifest's `[units] run` names none."""

    def __init__(
        out self, var manager: Self.M, var process: Self.P, var health: Self.H, var expected: Self.E, options: ObserveOptions
    ):
        """An observer over the four ports."""
        self.manager = manager^
        self.process = process^
        self.health = health^
        self.expected = expected^
        self.options = options
        self.cache = ArcPointer[_Cache](_Cache())
        self.run_of = List[_RunOf]()

    def with_run_of(self, service: String, var units: List[String]) -> Self:
        """The same observer, observing `service` through `units` whenever the manifest of its `current` names no `[units]
        run`, exactly as if it named them; a manifest that names any is read as it is. Given again for the same service, the
        last `units` stand; given none, the service is unmonitored as before."""
        var out = self.copy()
        var kept = List[_RunOf]()
        for i in range(len(out.run_of)):
            if out.run_of[i].service != service:
                kept.append(out.run_of[i].copy())
        kept.append(_RunOf(service, units^))
        out.run_of = kept^
        return out^

    def observe(self, svc: ServiceInput, deadline: Deadline) -> Observation:
        """Observes `svc` once. Each health probe may wait as long as `deadline` allows."""
        var read = List[RunUnitRestarts]()
        var found = _Found(ServiceState.absent(), VersionView.not_live(), HealthView.not_probed(), None)
        try:
            found = self._round(svc, deadline, read)
        except discard:
            found = _Found(
                ServiceState.unobserved(discard.reason, discard.detail), VersionView.not_live(), HealthView.not_probed(), None
            )
        return Observation(
            svc.service.copy(),
            found.state.copy(),
            found.version.copy(),
            found.health.copy(),
            svc.recorded_version.copy(),
            found.body.copy(),
            read^,
        )

    def _run_units(self, svc: ServiceInput, current_run: List[String]) -> List[String]:
        """The units a round reads: the manifest's, or those given for the service when the manifest names none."""
        if len(current_run) == 0:
            for i in range(len(self.run_of)):
                if self.run_of[i].service == svc.service:
                    return self.run_of[i].units.copy()
        return current_run.copy()

    def _round(
        self, svc: ServiceInput, deadline: Deadline, mut read: List[RunUnitRestarts]
    ) raises _Discard -> _Found:
        """One round of `svc`; `read` ends holding the restarts of its last read of the unit set that succeeded."""
        if not svc.current:
            return _Found(ServiceState.absent(), VersionView.not_live(), HealthView.not_probed(), None)
        var current_run = svc.current.value().run.copy()
        var health_url = svc.current.value().health_url.copy()
        var run = self._run_units(svc, current_run)
        if len(run) == 0:
            var health = HealthView.not_probed()
            var body = Optional[String]()
            if health_url:
                var judged = _judged(self._probe(svc.service, health_url.value(), None, deadline))
                health = judged.health.copy()
                body = judged.body.copy()
            return _Found(ServiceState.unmonitored(), VersionView.not_live(), health^, body^)
        var before = self._read_units(run, read)
        var state = _aggregate(before)
        var version = VersionView.not_live()
        var health = HealthView.not_probed()
        var body = Optional[String]()
        if state == ServiceState.live():
            version = self._version(svc, before)
            var judged = self._health(svc, health_url, run, before, deadline)
            health = judged.health.copy()
            body = judged.body.copy()
        var after = self._read_units(run, read)
        for i in range(len(run)):
            if before[i].active != after[i].active or not same_optional(before[i].main_pid, after[i].main_pid):
                raise _Discard(
                    UnobservedReason.CHANGED_DURING_ROUND,
                    run[i]
                    + " changed while it was observed: "
                    + String(before[i].active)
                    + " pid "
                    + debug_u32(before[i].main_pid)
                    + ", then "
                    + String(after[i].active)
                    + " pid "
                    + debug_u32(after[i].main_pid),
                )
        return _Found(state^, version^, health^, body^)

    def _read_units(self, run: List[String], mut read: List[RunUnitRestarts]) raises _Discard -> List[UnitState]:
        """One read of every unit of `run`; when it succeeds, `read` holds its restarts."""
        var units = List[UnitState]()
        for i in range(len(run)):
            try:
                units.append(self.manager.unit_state(run[i]))
            except e:
                raise _Discard(UnobservedReason.MANAGER_ERROR, String(e))
        var counted = List[RunUnitRestarts]()
        for i in range(len(run)):
            if units[i].restarts:
                counted.append(RunUnitRestarts(run[i], units[i].restarts.value().copy()))
        read = counted^
        return units^

    def _identity(self, pid: UInt32) raises _Discard -> ProcessIdentity:
        """Who `pid` is, a port error read as a discarded round."""
        try:
            return self.process.identity(pid)
        except e:
            raise _Discard(UnobservedReason.PROC_ERROR, String(e))

    def _exe_stat(self, pid: UInt32) raises _Discard -> ExeStat:
        """What `pid`'s executable is, a port error read as a discarded round."""
        try:
            return self.process.exe_stat(pid)
        except e:
            raise _Discard(UnobservedReason.PROC_ERROR, String(e))

    def _exe_digest(self, pid: UInt32) raises _Discard -> Digest:
        """The digest of `pid`'s executable, a port error read as a discarded round."""
        try:
            return self.process.exe_digest(pid)
        except e:
            raise _Discard(UnobservedReason.PROC_ERROR, String(e))

    def _version(self, svc: ServiceInput, units: List[UnitState]) raises _Discard -> VersionView:
        """The version part of a live round."""
        if not svc.recorded_version:
            return VersionView.unknown()
        var recorded = svc.recorded_version.value().copy()
        var main = Optional[UInt32]()
        for i in range(len(units)):
            if units[i].active == ActiveState.ACTIVE:
                main = units[i].main_pid.copy()
                break
        if not main:
            return VersionView.unknown()
        var pid = main.value()
        var unconfirmed = VersionView.recorded(recorded, False)
        if not self.options.confirm_exe_hash:
            return unconfirmed^
        var sealed_found = self.expected.digest(svc.service, recorded)
        if not sealed_found:
            return unconfirmed^
        var sealed = sealed_found.value().copy()
        var first = self._identity(pid)
        var key = _ExeKey(first, self._exe_stat(pid))
        var cached = self._cached(svc.service, key)
        var digest = Digest(fill=0)
        if cached:
            digest = cached.value().copy()
        else:
            digest = self._exe_digest(pid)
        var second = self._identity(pid)
        if first != second:
            return VersionView.unknown()
        self._remember(svc.service, key, digest)
        if same_digest(digest, sealed):
            return VersionView.recorded(recorded, True)
        return VersionView.mismatch(
            recorded,
            "the running executable's SHA-256 is " + hex_digest(digest) + ", not the sealed " + hex_digest(sealed),
        )

    def _cached(self, service: String, key: _ExeKey) -> Optional[Digest]:
        """The cached digest of `service`'s executable, if it was taken of `key`."""
        self.cache[].lock.lock()
        var found = Optional[Digest]()
        for i in range(len(self.cache[].entries)):
            if self.cache[].entries[i].service == service:
                if self.cache[].entries[i].key == key:
                    found = Optional[Digest](self.cache[].entries[i].digest.copy())
                break
        self.cache[].lock.unlock()
        return found^

    def _remember(self, service: String, key: _ExeKey, digest: Digest):
        """Keeps `digest` as the digest of `service`'s executable taken of `key`."""
        self.cache[].lock.lock()
        var placed = False
        for i in range(len(self.cache[].entries)):
            if self.cache[].entries[i].service == service:
                self.cache[].entries[i] = _Cached(service, key.copy(), digest)
                placed = True
                break
        if not placed:
            self.cache[].entries.append(_Cached(service, key.copy(), digest))
        self.cache[].lock.unlock()

    def _health(
        self,
        svc: ServiceInput,
        template: Optional[String],
        run: List[String],
        units: List[UnitState],
        deadline: Deadline,
    ) raises _Discard -> _Found:
        """The health part of a live round over the run units `run`, whose states are `units`, and the body of the first
        failure."""
        if not template:
            return _Found(ServiceState.live(), VersionView.not_live(), HealthView.not_probed(), None)
        var first_failure = Optional[_Failure]()
        for i in range(len(run)):
            if units[i].active == ActiveState.ACTIVE:
                var failure = self._probe(svc.service, template.value(), Optional[String](run[i]), deadline)
                if not first_failure:
                    first_failure = failure^
        return _judged(first_failure)

    def _probe(
        self, service: String, template: String, unit: Optional[String], deadline: Deadline
    ) raises _Discard -> Optional[_Failure]:
        """One probe of the instance `unit`, or of the service with no run unit: none when it is healthy. With no unit, a
        `{port}` has nothing to be filled from and is invalid."""
        var invalid = Optional[_Failure](_Failure(UnhealthyReason.URL_INVALID, None))
        var text = template.copy()
        if PORT_PLACEHOLDER in template:
            var port = Optional[UInt16]()
            if unit:
                port = _instance_port(service, unit.value())
            if not port:
                return invalid^
            text = template.replace(PORT_PLACEHOLDER, String(port.value()))
        var parsed = Optional[HealthUrl]()
        try:
            parsed = Optional[HealthUrl](HealthUrl.parse(text))
        except:
            return invalid^
        var url = parsed.value().copy()
        try:
            var reply = self.health.get(url, deadline)
            var reason = _judge(reply.status)
            if reason:
                return Optional[_Failure](_Failure(reason.value(), _body_text(reply.body)))
            return None
        except e:
            if e.kind == ObserveError.UNREACHABLE:
                return Optional[_Failure](_Failure(UnhealthyReason.UNREACHABLE, None))
            raise _Discard(UnobservedReason.HEALTH_ERROR, service + ": " + String(e))
