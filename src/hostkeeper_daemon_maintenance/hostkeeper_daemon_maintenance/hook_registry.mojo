# =============================================================================
# hook_registry.mojo -- the kinds a host holds, as one port: which kind has work, and each step asked of a kind.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/registry.rs (lines 1-55). The Rust `Registry` holds
# `Box<dyn MaintenanceKind>` by kind; here the registry is the trait `KindSet` (every method takes the kind first, and a
# kind the host holds no work for raises `KindError.unsupported`) and the production implementation is `Registry[L, R]`, which
# holds the two Linux kinds as typed slots: `linux` and `reboot`. Every other kind is not held. `stubs()` is the registry of
# a host whose work is not written (`Unsupported` in both slots); `with_linux` / `with_reboot` put work in a slot, changing its
# type, as the Rust `with` replaces an entry. A Mac holds `MacRegistry[M, X, P]`: its `macos`, `xcode` and `probe` kinds as typed slots
# and `reboot` as `Unsupported(reboot)` (a Mac has no reboot kind), held in the Rust's order: macos, xcode, reboot, probe.
#
# Deviations from the Rust: a host's registry is a type (`Registry`, `MacRegistry`), not a map of trait objects; no `get(kind)` (it returned a trait object): each step is a method of the set; `restart` answers
# False for a kind the set does not hold (the Rust asked `get(kind).ok().and_then(restart)`); the platform is not an argument
# (the daemon builds the registry it wants, per platform).
# =============================================================================

from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind, Unsupported
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams


trait KindSet(Copyable, Deinitable, Movable):
    """The kinds of a host: the work each has, as one port."""

    def holds(self, kind: Kind) -> Bool:
        """Whether the set has work (even stub work) for `kind`."""
        ...

    def kinds(self) -> List[Kind]:
        """The kinds held, in cutover order."""
        ...

    def prepare(self, kind: Kind, params: MaintainParams) raises KindError:
        """`kind`'s prepare; an unheld kind raises `KindError.unsupported(kind)`."""
        ...

    def cutover(self, kind: Kind, params: MaintainParams) raises KindError -> Cutover:
        """`kind`'s cutover; an unheld kind raises `KindError.unsupported(kind)`."""
        ...

    def restart(self, kind: Kind, params: MaintainParams) raises KindError -> Bool:
        """`kind`'s own restart; False when the kind has none or is not held."""
        ...

    def after_reboot(self, kind: Kind, params: MaintainParams) raises KindError -> String:
        """`kind`'s after_reboot; an unheld kind raises `KindError.unsupported(kind)`."""
        ...

    def verify(self, kind: Kind, params: MaintainParams) raises KindError:
        """`kind`'s verify; an unheld kind raises `KindError.unsupported(kind)`."""
        ...


struct Registry[L: MaintenanceKind, R: MaintenanceKind](KindSet, Copyable, Movable):
    """The two Linux kinds of a host: `linux` and `reboot`."""

    var _linux: Self.L
    var _reboot: Self.R

    def __init__(out self, var linux: Self.L, var reboot: Self.R):
        self._linux = linux^
        self._reboot = reboot^

    def with_linux[N: MaintenanceKind](var self, var work: N) -> Registry[N, Self.R]:
        """The same registry with `work` as its `linux` kind."""
        return Registry[N, Self.R](work^, self._reboot.copy())

    def with_reboot[N: MaintenanceKind](var self, var work: N) -> Registry[Self.L, N]:
        """The same registry with `work` as its `reboot` kind."""
        return Registry[Self.L, N](self._linux.copy(), work^)

    def holds(self, kind: Kind) -> Bool:
        """True for linux and reboot."""
        return kind == Kind.linux() or kind == Kind.reboot()

    def kinds(self) -> List[Kind]:
        """[linux, reboot]."""
        var out = List[Kind]()
        out.append(Kind.linux())
        out.append(Kind.reboot())
        return out^

    def prepare(self, kind: Kind, params: MaintainParams) raises KindError:
        if kind == Kind.linux():
            self._linux.prepare(params)
        elif kind == Kind.reboot():
            self._reboot.prepare(params)
        else:
            raise KindError.unsupported(kind)

    def cutover(self, kind: Kind, params: MaintainParams) raises KindError -> Cutover:
        if kind == Kind.linux():
            return self._linux.cutover(params)
        if kind == Kind.reboot():
            return self._reboot.cutover(params)
        raise KindError.unsupported(kind)

    def restart(self, kind: Kind, params: MaintainParams) raises KindError -> Bool:
        if kind == Kind.linux():
            return self._linux.restart(params)
        if kind == Kind.reboot():
            return self._reboot.restart(params)
        return False

    def after_reboot(self, kind: Kind, params: MaintainParams) raises KindError -> String:
        if kind == Kind.linux():
            return self._linux.after_reboot(params)
        if kind == Kind.reboot():
            return self._reboot.after_reboot(params)
        raise KindError.unsupported(kind)

    def verify(self, kind: Kind, params: MaintainParams) raises KindError:
        if kind == Kind.linux():
            self._linux.verify(params)
        elif kind == Kind.reboot():
            self._reboot.verify(params)
        else:
            raise KindError.unsupported(kind)


def stubs() -> Registry[Unsupported, Unsupported]:
    """The registry of a Linux or OpenRC host whose kinds are not written: `Unsupported(linux)` and `Unsupported(reboot)`."""
    return Registry[Unsupported, Unsupported](Unsupported(Kind.linux()), Unsupported(Kind.reboot()))


struct MacRegistry[M: MaintenanceKind, X: MaintenanceKind, P: MaintenanceKind](KindSet, Copyable, Movable):
    """The kinds of a Mac: `macos`, `xcode`, `probe`, and the `reboot` a Mac does not have (`Unsupported`), in the Rust's order of
    cutover: macos, xcode, reboot, probe."""

    var _macos: Self.M
    var _xcode: Self.X
    var _reboot: Unsupported
    var _probe: Self.P

    def __init__(out self, var macos: Self.M, var xcode: Self.X, var probe: Self.P):
        self._macos = macos^
        self._xcode = xcode^
        self._reboot = Unsupported(Kind.reboot())
        self._probe = probe^

    def holds(self, kind: Kind) -> Bool:
        """True for macos, xcode, reboot and probe."""
        return kind == Kind.macos() or kind == Kind.xcode() or kind == Kind.reboot() or kind == Kind.probe()

    def kinds(self) -> List[Kind]:
        """[macos, xcode, reboot, probe]."""
        var out = List[Kind]()
        out.append(Kind.macos())
        out.append(Kind.xcode())
        out.append(Kind.reboot())
        out.append(Kind.probe())
        return out^

    def prepare(self, kind: Kind, params: MaintainParams) raises KindError:
        if kind == Kind.macos():
            self._macos.prepare(params)
        elif kind == Kind.xcode():
            self._xcode.prepare(params)
        elif kind == Kind.reboot():
            self._reboot.prepare(params)
        elif kind == Kind.probe():
            self._probe.prepare(params)
        else:
            raise KindError.unsupported(kind)

    def cutover(self, kind: Kind, params: MaintainParams) raises KindError -> Cutover:
        if kind == Kind.macos():
            return self._macos.cutover(params)
        if kind == Kind.xcode():
            return self._xcode.cutover(params)
        if kind == Kind.reboot():
            return self._reboot.cutover(params)
        if kind == Kind.probe():
            return self._probe.cutover(params)
        raise KindError.unsupported(kind)

    def restart(self, kind: Kind, params: MaintainParams) raises KindError -> Bool:
        if kind == Kind.macos():
            return self._macos.restart(params)
        if kind == Kind.xcode():
            return self._xcode.restart(params)
        if kind == Kind.reboot():
            return self._reboot.restart(params)
        if kind == Kind.probe():
            return self._probe.restart(params)
        return False

    def after_reboot(self, kind: Kind, params: MaintainParams) raises KindError -> String:
        if kind == Kind.macos():
            return self._macos.after_reboot(params)
        if kind == Kind.xcode():
            return self._xcode.after_reboot(params)
        if kind == Kind.reboot():
            return self._reboot.after_reboot(params)
        if kind == Kind.probe():
            return self._probe.after_reboot(params)
        raise KindError.unsupported(kind)

    def verify(self, kind: Kind, params: MaintainParams) raises KindError:
        if kind == Kind.macos():
            self._macos.verify(params)
        elif kind == Kind.xcode():
            self._xcode.verify(params)
        elif kind == Kind.reboot():
            self._reboot.verify(params)
        elif kind == Kind.probe():
            self._probe.verify(params)
        else:
            raise KindError.unsupported(kind)
