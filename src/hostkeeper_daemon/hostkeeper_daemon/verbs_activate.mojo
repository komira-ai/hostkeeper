# =============================================================================
# verbs_activate.mojo -- `hostkeeper activate`: the host-local switch of a service to a version the host already keeps.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/verbs/force/activate.rs (docs/design/hostkeeper-design.md, Q16), run by root with the
# daemon stopped and the coordinator and the network out of reach (`local`).
#
# It is a force (`verbs_force`) that fetches nothing and stages nothing:
#
#   * Refused before anything changes: the service `hostkeeper` (`self_service`); a service whose first install or uninstall is
#     unfinished (`installing`, `uninstalling`); a version the host does not keep whole, a directory and its seal (`not_kept`, with
#     the versions it keeps); a version whose tree no longer has the digest its seal holds, checked again now
#     (`release_unreadable`); a step record that cannot be read. A manifest that does not read for the service and version is the
#     verdict `Failed` before the commit, as for a force.
#   * With `--pin`, the pin (`pin`) is written next, before the switch, so the daemon started after a crash holds the
#     coordinator's orders all the same.
#   * Then the force's steps 4 to 18: an unfinished hooked update is closed `forced_over` and the unit of its running step stopped
#     by name, the force record is journaled, and the switch runs from the target's manifest and its installer alone. Nothing of
#     the version left is run: its manifest is read for the names of its units, which the service manager stops. A record left
#     with no verdict by a crash is the journal the daemon's start pass runs again from its top (`verbs_force.resume`); an
#     `activate` run before that starts a force record of its own over it.
#
# The switch is final, as a force's is: no step of an update runs (the target's `boot` step does, as for any force), nothing is
# reverted when the target's boot step fails or its units do not start (`boot_step_failed`, `hook_not_run`, `start_failed`), and
# the repair is another `activate`. The force record names no order id and keeps the try of the service's last record, so the
# coordinator's tries go on past it.
#
# Deviations from the Rust:
#   * `Result<X, Reply>` is `raises Reply -> X`. The Rust tuple `(Target, PackageDigest)` is `KeptTarget`.
#   * `kept` sorts by the time each seal was last written, newest first (`Sealed.mtime_ns` is the Rust `SystemTime`), then by name
#     in byte order, as the Rust tuple comparison does.
#   * The two links of the Rust's `and_then` chain that follow `check_tree` and `read_seal` (`Seal::parse`, then `PackageDigest::new`
#     of the seal's package digest) are the functions `parsed_seal` and `seal_package_digest`, so that a test can give them a seal
#     that does not parse and one that names no package digest, which a tree that passed `check_tree` never shows.
#   * The lock the Rust holds in `activate` is taken by `verbs_force_begin.locked`, which returns it; it is passed to the switch.
# =============================================================================

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_steps._sys import IoError, join
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import Protected, Sealed, prune_inputs
from hostkeeper_steps.seal import Seal, read_seal

from hostkeeper_daemon.ctx import Ctx
from hostkeeper_daemon.installed import CURRENT, linked_version
from hostkeeper_daemon.locks import Package, ServiceGuard
from hostkeeper_daemon.order_types import SELF_SERVICE, HookedVerb, PackageDigest
from hostkeeper_daemon.pin import write as write_pin
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.verbs_force_begin import Journal, begin, lifecycle_check, locked, read_manifest
from hostkeeper_daemon.verbs_force_switch import run as run_switch
from hostkeeper_daemon.verbs_force_target import ForceTarget
from hostkeeper_daemon.verbs_update import last_record


struct KeptTarget(Copyable, Movable):
    """The target of an activate and its package digest, from what the host keeps."""

    var target: ForceTarget
    """The version directory's manifest and entry, and its tree digest."""
    var digest: PackageDigest
    """The package digest the version's seal names."""

    def __init__(out self, var target: ForceTarget, var digest: PackageDigest):
        self.target = target^
        self.digest = digest^


def _newer(a: Sealed, b: Sealed) -> Bool:
    """Whether `a` was staged after `b`, ties broken by the greater name (the Rust tuple order, read from its top)."""
    if a.mtime_ns != b.mtime_ns:
        return a.mtime_ns > b.mtime_ns
    return a.version > b.version


def kept(layout: Layout) raises IoError -> List[String]:
    """The versions of the package directory `layout` the host keeps whole, a directory and its seal, newest staged first (by the
    time its seal was written, then by name). The error is the directory's, when it cannot be read."""
    var inputs = prune_inputs(layout, Protected())
    var whole = List[Sealed]()
    for i in range(len(inputs.seals)):
        ref sealed = inputs.seals[i]
        var there = False
        for j in range(len(inputs.versions)):
            if inputs.versions[j] == sealed.version:
                there = True
                break
        if not there:
            continue
        var at = len(whole)
        for j in range(len(whole)):
            if _newer(sealed, whole[j]):
                at = j
                break
        whole.insert(at, sealed.copy())
    var out = List[String]()
    for i in range(len(whole)):
        out.append(whole[i].version.copy())
    return out^


def listing(packages: String, service: ServiceName) -> String:
    """The kept versions of `service` in the packages directory `packages`, as a refusal names them: `2.0.0 (current), 1.0.0`, or
    `none`."""
    var layout = Layout.package(join(packages, service.as_str()))
    var current = linked_version(packages, service, CURRENT)
    var versions = List[String]()
    try:
        versions = kept(layout)
    except:
        pass
    var named = List[String]()
    for i in range(len(versions)):
        if current and current.value().as_str() == versions[i]:
            named.append(versions[i] + " (current)")
        else:
            named.append(versions[i].copy())
    if len(named) == 0:
        return String("none")
    return ", ".join(named)


def activate[P: DaemonPorts](ctx: Ctx[P], service: ServiceName, version: Version, pin: Bool) -> Reply:
    """`hostkeeper activate`: `service` switched to `version`, which the host keeps, pinned there first when `pin` is set."""
    if service.as_str() == SELF_SERVICE:
        return Reply.refused(
            Refusal.SELF_SERVICE, service.as_str() + " updates itself by its own path, never by an activate"
        )
    var found: KeptTarget
    try:
        found = kept_target(ctx, service, version)
        lifecycle_check(ctx, service)
        _ = last_record(ctx, service)
    except refused:
        return refused^
    if pin:
        try:
            write_pin(ctx.dirs.state, service, version)
        except error:
            return Reply.refused(Refusal.STORE_FAILED, "the pin: " + String(error))
    var package = Package(HookedVerb.FORCE, version.copy(), found.digest.copy())
    var journal = Journal(
        service.copy(), version.copy(), found.digest.copy(), Optional[UInt64](), 0, Optional[String]()
    )
    try:
        var guard = locked(ctx, service, package, Optional[ServiceGuard]())
        var journaled = begin(ctx, journal^, found.target)
        return run_switch(ctx, guard^, journaled.rec.copy(), journaled.force.copy(), found.target)
    except reply:
        return reply^


def kept_target[
    P: DaemonPorts
](ctx: Ctx[P], service: ServiceName, version: Version) raises Reply -> KeptTarget:
    """The target of an activate of `service` to `version`, and its package digest, from what the host keeps: refused `not_kept`
    when there is no directory and seal of it, `release_unreadable` when its tree is not as its seal says."""
    var layout = Layout.package(join(ctx.dirs.packages, service.as_str()))
    var held = List[String]()
    try:
        held = kept(layout)
    except:
        pass
    var is_kept = False
    for i in range(len(held)):
        if held[i] == version.as_str():
            is_kept = True
            break
    if not is_kept:
        raise Reply.refused(
            Refusal.NOT_KEPT,
            service.as_str()
            + " "
            + version.as_str()
            + " is not kept on this host, which keeps "
            + listing(ctx.dirs.packages, service),
        )
    var bytes: List[UInt8]
    try:
        layout.check_tree(version.as_str())
        bytes = read_seal(layout.seal_path(version.as_str()))
    except error:
        raise _unreadable(service, version, String(error))
    var seal = parsed_seal(service, version, Span(bytes))
    var digest = seal_package_digest(service, version, seal)
    var both = read_manifest(ctx, service, version, layout.version_path(version.as_str()))
    var target = ForceTarget(both.manifest.copy(), both.entry.copy(), seal.tree_digest())
    return KeptTarget(target^, digest^)


def parsed_seal(service: ServiceName, version: Version, bytes: Span[UInt8, _]) raises Reply -> Seal:
    """The seal `bytes` hold, or the refusal `release_unreadable` naming why it does not parse (the Rust chains this onto the check
    of the tree in one `and_then`; here it is a function of its own so that a test can give it bytes)."""
    try:
        return Seal.parse(bytes)
    except error:
        raise _unreadable(service, version, String(error))


def seal_package_digest(service: ServiceName, version: Version, seal: Seal) raises Reply -> PackageDigest:
    """The package digest `seal` names, or the refusal `release_unreadable` when it names none."""
    var digest = PackageDigest.new(seal.package_digest())
    if not digest:
        raise _unreadable(service, version, String("its seal names no package digest"))
    return digest.take()


def _unreadable(service: ServiceName, version: Version, why: String) -> Reply:
    """The refusal of a version whose tree or seal is not as the seal says."""
    return Reply.refused(
        Refusal.RELEASE_UNREADABLE,
        service.as_str() + " " + version.as_str() + " is not as its seal says: " + why,
    )
