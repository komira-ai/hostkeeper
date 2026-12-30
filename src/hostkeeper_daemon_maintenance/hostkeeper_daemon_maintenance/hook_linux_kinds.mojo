# =============================================================================
# hook_linux_kinds.mojo -- the check put in front of the work of the `linux` and `reboot` kinds.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_hook/linux.rs lines 312-361 (`Checked`, `kinds`). `Checked` is a kind whose `prepare`, `cutover`
# and `after_reboot` are its work's and whose `verify` is the shared check's; `kinds` puts one check in front of the work of `linux` and of
# `reboot` and gives the registry of the two. The two `Checked` share ONE check (the host is read by whichever kind the hook checks first).
#
# Deviations from the Rust:
#   * `Box<dyn MaintenanceKind>` and `Arc<LinuxCheck>` are the type parameters `W` and `K` and an `ArcPointer[K]` (a `Checked` is Copyable: copies share the check);
#     the check's trait `KindCheck` is new (it keeps `Checked` to two type parameters instead of the check's five);
#   * `Checked.restart` answers False and does not forward: the Rust leaves the trait default (`None`: the host's rebooter reboots) and forwards nothing (S7);
#   * `kinds` returns the `Registry[Checked[L, K], Checked[R, K]]` of `hook_registry` (two typed slots), not a registry of boxes.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.hook_params import Kind, MaintainParams
from hostkeeper_daemon_maintenance.hook_registry import Registry


trait KindCheck(Copyable, Deinitable, Movable):
    """A check of a host after its kind was applied (implemented by `LinuxCheck`)."""

    def verify(self, kind: Kind, params: MaintainParams) raises KindError:
        """What `verify` of `kind` fails on."""
        ...


struct Checked[W: MaintenanceKind, K: KindCheck](MaintenanceKind, Copyable, Movable):
    """A kind's work with the shared check as its verify."""

    var kind: Kind
    """The kind this is (`Kind.linux()` or `Kind.reboot()`)."""
    var work: Self.W
    var check: ArcPointer[Self.K]
    """Shared by every `Checked` of one registry."""

    def __init__(out self, kind: Kind, var work: Self.W, var check: ArcPointer[Self.K]):
        self.kind = kind
        self.work = work^
        self.check = check^

    def prepare(self, params: MaintainParams) raises KindError:
        self.work.prepare(params)

    def cutover(self, params: MaintainParams) raises KindError -> Cutover:
        return self.work.cutover(params)

    def restart(self, params: MaintainParams) raises KindError -> Bool:
        """False: the work's own restart is not forwarded (the host's rebooter reboots)."""
        return False

    def after_reboot(self, params: MaintainParams) raises KindError -> String:
        return self.work.after_reboot(params)

    def verify(self, params: MaintainParams) raises KindError:
        self.check[].verify(self.kind, params)


def kinds[
    L: MaintenanceKind, R: MaintenanceKind, K: KindCheck
](var check: K, var linux: L, var reboot: R) -> Registry[Checked[L, K], Checked[R, K]]:
    """The registry of the two Linux kinds, `check` in front of both (one `ArcPointer[K]`, copied into both `Checked`)."""
    var shared = ArcPointer[K](check^)
    return Registry[Checked[L, K], Checked[R, K]](
        Checked[L, K](Kind.linux(), linux^, shared.copy()), Checked[R, K](Kind.reboot(), reboot^, shared^)
    )
