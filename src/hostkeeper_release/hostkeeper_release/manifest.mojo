# =============================================================================
# manifest.mojo -- the rules of a manifest.
# =============================================================================
#
# The port of the rules of crates/hostkeeper-release/src/manifest.rs (its error
# is `manifest_error.mojo`; `HostkeeperVersion` is `hostkeeper_config`'s).
#
# `check_manifest` applies every rule that needs no host and no knowledge of the
# entry's installer: the coordinator runs it on every entry of a set.
# `check_manifest_for` adds the rules of the entry's installer, which only the
# daemon applies, but for the rules of the hook's program and boot step, which
# depend on whether the installer is native (`check_hook_of`). The rules run in
# a fixed order and the first broken one is the answer: the size, the counts,
# `min_hostkeeper`, the hook, `run`, the health URL, `place`, `params`, the
# containers, the installer bounds, the readiness policy; then, in
# `check_manifest_for`, the installer's fields, the hook's last.
# =============================================================================

from hostkeeper_config import (
    HostkeeperVersion,
    Platform,
    ServiceName,
    UnitName,
    check_health_url,
    check_path,
    check_relative,
    is_boot_step,
    is_drain_step,
    is_resume_step,
    is_within,
    launchd_label,
    plist_label,
    refused_prefixes,
)
from hostkeeper_proto.release import Container, Hook, InstallerBounds, Manifest, Place
from proto_codec import encode_proto
from hostkeeper_release._sort import sorted_strings

from hostkeeper_release.installer import Installer
from hostkeeper_release.limits import (
    MAX_CONTAINERS,
    MAX_INSTALLER_SECS,
    MAX_MANIFEST_BYTES,
    MAX_PARAMS,
    MAX_PLACE,
    MAX_RUN,
    MIN_HOST_PORT,
)
from hostkeeper_release.manifest_error import ManifestError
from hostkeeper_release.readiness import check_readiness

comptime PLACE_UNIT = "unit"
"""The `kind` of a `place` entry that links a unit file."""
comptime PLACE_FILE = "file"
"""The `kind` of a `place` entry that links a file to an absolute path."""

comptime _U64_MAX: UInt64 = 18446744073709551615


def check_manifest(
    service: ServiceName, platform: Platform, manifest: Manifest
) raises ManifestError:
    """Applies the rules of every manifest of `service` for `platform`, whatever its installer and host. The platform
    decides the unit names: systemd units on Linux, launchd labels on macOS.
    """
    var bytes = MAX_MANIFEST_BYTES + 1
    try:
        bytes = len(encode_proto(manifest))
    except:
        # A message that cannot be encoded is far over the limit.
        pass
    if bytes > MAX_MANIFEST_BYTES:
        raise ManifestError.too_large(bytes)
    _counts(manifest)
    _ = min_hostkeeper(manifest)
    if manifest.hook:
        _check_hook(manifest.hook.value())
    var name = service.as_str()
    for i in range(len(manifest.run)):
        _run_unit(name, platform, manifest.run[i])
    if manifest.health_url:
        var url = manifest.health_url.value().copy()
        try:
            check_health_url(name, manifest.run, url)
        except e:
            raise ManifestError.health_url(url, String(e))
    _places(name, platform, manifest.place)
    _params(manifest)
    _containers(name, manifest.run, manifest.containers)
    if manifest.installer_bounds:
        _installer_bounds(manifest.installer_bounds.value())
    check_readiness(manifest)


def check_manifest_for(
    service: ServiceName, platform: Platform, installer: Installer, manifest: Manifest
) raises ManifestError:
    """Applies `check_manifest`, then the rules of `installer`: the fields it requires present and those it refuses
    absent.
    """
    check_manifest(service, platform, manifest)
    var spelled = installer.as_str()
    if not manifest.hook:
        raise ManifestError.missing(spelled, "hook")
    if not manifest.installer_bounds:
        raise ManifestError.missing(spelled, "installer_bounds")
    if not manifest.package:
        raise ManifestError.missing(spelled, "package")
    if len(manifest.place) > 0:
        raise ManifestError.refused(spelled, "place")
    if len(manifest.containers) > 0:
        raise ManifestError.refused(spelled, "containers")
    check_hook_of(installer.is_native(), manifest)


def check_hook_of(native: Bool, manifest: Manifest) raises ManifestError:
    """The rules of the hook that depend on the entry's installer. `hook.command` may be empty for every installer.
    When it is not, its program is an absolute path of plain names on a native entry, and a relative path of plain
    names on any other; its arguments are free. `hook.boot`, `hook.drain` and `hook.resume` need a `hook.command` for
    every installer.
    """
    if not manifest.hook:
        return
    ref hook = manifest.hook.value()
    if len(hook.command) == 0:
        if hook.boot:
            raise ManifestError.boot_without_command(hook.boot.value())
        if hook.drain:
            raise ManifestError.maintenance_without_command("drain", hook.drain.value())
        if hook.resume:
            raise ManifestError.maintenance_without_command("resume", hook.resume.value())
        return
    var program = hook.command[0].copy()
    if native:
        # A space is a path character here: a `.pkg` installs under `/Library/Application Support/`, and the program
        # is run by its argument vector, never by a shell. Every other rule of the grammar holds.
        try:
            check_path(program.replace(" ", "_"))
        except e:
            raise ManifestError.native_hook_program(program, String(e))
    else:
        try:
            check_relative(program)
        except e:
            raise ManifestError.hook_program(program, String(e))


def min_hostkeeper(manifest: Manifest) raises ManifestError -> HostkeeperVersion:
    """Parses `min_hostkeeper`, which every manifest gives."""
    try:
        return HostkeeperVersion.parse(manifest.min_hostkeeper)
    except e:
        raise ManifestError.min_hostkeeper(String(e))


def _maintenance_steps(hook: Hook) raises ManifestError:
    """`hook.drain` and `hook.resume`: each of its step's grammar, both or neither, and no step named by two of
    `boot`, `drain` and `resume`.
    """
    if hook.drain and not is_drain_step(hook.drain.value()):
        raise ManifestError.maintenance_step("drain", hook.drain.value())
    if hook.resume and not is_resume_step(hook.resume.value()):
        raise ManifestError.maintenance_step("resume", hook.resume.value())
    if hook.drain and not hook.resume:
        raise ManifestError.maintenance_pair("drain", "resume", hook.drain.value())
    if hook.resume and not hook.drain:
        raise ManifestError.maintenance_pair("resume", "drain", hook.resume.value())
    if hook.boot and hook.drain and hook.boot.value() == hook.drain.value():
        raise ManifestError.step_named_twice("boot", "drain", hook.boot.value())
    if hook.boot and hook.resume and hook.boot.value() == hook.resume.value():
        raise ManifestError.step_named_twice("boot", "resume", hook.boot.value())
    if hook.drain and hook.resume and hook.drain.value() == hook.resume.value():
        raise ManifestError.step_named_twice("drain", "resume", hook.drain.value())


def _counts(manifest: Manifest) raises ManifestError:
    if len(manifest.run) > MAX_RUN:
        raise ManifestError.too_many("run", len(manifest.run), MAX_RUN)
    if len(manifest.place) > MAX_PLACE:
        raise ManifestError.too_many("place", len(manifest.place), MAX_PLACE)
    if len(manifest.params) > MAX_PARAMS:
        raise ManifestError.too_many("params", len(manifest.params), MAX_PARAMS)
    if len(manifest.containers) > MAX_CONTAINERS:
        raise ManifestError.too_many("containers", len(manifest.containers), MAX_CONTAINERS)


def _check_hook(hook: Hook) raises ManifestError:
    """The hook: its boot, drain and resume steps' names and its bounds."""
    if hook.boot and not is_boot_step(hook.boot.value()):
        raise ManifestError.boot(hook.boot.value())
    _maintenance_steps(hook)
    if not hook.timeout_secs:
        raise ManifestError.no_step_bounds()
    ref bounds = hook.timeout_secs.value()
    if bounds.cutover == 0:
        raise ManifestError.zero_bound("cutover")
    if bounds.verify == 0:
        raise ManifestError.zero_bound("verify")
    if bounds.rollback == 0:
        raise ManifestError.zero_bound("rollback")
    if bounds.cleanup == 0:
        raise ManifestError.zero_bound("cleanup")
    if bounds.uninstall and bounds.uninstall.value() == 0:
        raise ManifestError.zero_bound("uninstall")
    var enough = False
    if bounds.verify <= _U64_MAX - bounds.rollback:
        enough = hook.verify_deadline_secs >= bounds.verify + bounds.rollback
    if not enough:
        raise ManifestError.deadline_too_short(
            hook.verify_deadline_secs, bounds.verify, bounds.rollback
        )
    if hook.promotion_ceiling_secs and hook.promotion_ceiling_secs.value() == 0:
        raise ManifestError.zero_promotion_ceiling()
    if hook.rollback_defer_secs and hook.rollback_defer_secs.value() == 0:
        raise ManifestError.zero_rollback_defer()


def _is_launchd(platform: Platform) -> Bool:
    """Whether `platform` runs services under launchd rather than systemd."""
    return platform == Platform.MACOS_ARM64


def _run_unit(service: String, platform: Platform, unit: String) raises ManifestError:
    """A `run` entry: on a launchd platform a label of the service, on any other a systemd unit of the service
    (`.service`, `.socket` or `.timer`; no template).
    """
    try:
        if _is_launchd(platform):
            _ = launchd_label(service, unit)
        else:
            _ = UnitName.of(service, unit, False)
    except e:
        raise ManifestError.run_unit(unit, String(e))


def _places(service: String, platform: Platform, places: List[Place]) raises ManifestError:
    """The `place` entries: a relative source, and a unit file of the service or an absolute path outside the refused
    prefixes; no path twice.
    """
    var seen = Dict[String, Bool]()
    for i in range(len(places)):
        ref place = places[i]
        try:
            check_relative(place.source)
        except e:
            raise ManifestError.place_source(place.source, String(e))
        if place.kind == PLACE_UNIT:
            _place_unit(service, platform, place.path)
        elif place.kind == PLACE_FILE:
            _place_file(place.path)
        else:
            raise ManifestError.place_kind(place.source, place.kind)
        # Neither the kind nor the checked path holds a `:` that could join two pairs ambiguously.
        var key = place.kind + ":" + place.path
        if key in seen:
            raise ManifestError.duplicate_place(place.path)
        seen[key] = True


def _place_unit(service: String, platform: Platform, path: String) raises ManifestError:
    """A unit file a package places: on a launchd platform `<label>.plist` of a label of the service, on any other a
    systemd unit of the service, templates allowed.
    """
    try:
        if _is_launchd(platform):
            _ = plist_label(service, path)
        else:
            _ = UnitName.of(service, path, True)
    except e:
        raise ManifestError.place_unit(path, String(e))


def _place_file(path: String) raises ManifestError:
    """A file a package places: absolute, in the path grammar, and none of the refused prefixes or below one."""
    try:
        check_path(path)
    except e:
        raise ManifestError.place_path(path, String(e))
    var prefixes = refused_prefixes()
    for i in range(len(prefixes)):
        if is_within(path, prefixes[i]):
            raise ManifestError.reserved_path(path, prefixes[i])


def _params(manifest: Manifest) raises ManifestError:
    """`params`: no key in the namespace `updater.`, and every value set. Keys are walked in sorted order."""
    var keys = List[String]()
    for item in manifest.params.items():
        keys.append(String(item.key))
    keys = sorted_strings(keys)
    for i in range(len(keys)):
        ref key = keys[i]
        if key == "updater" or key.startswith("updater."):
            raise ManifestError.reserved_param(key)
        if manifest.params.get(key).value()._oneof0_case == 0:
            raise ManifestError.empty_param(key)


def _containers(
    service: String, run: List[String], containers: List[Container]
) raises ManifestError:
    """The containers: each unit a `.service` of the service, in `run` and no other container's; ports a host may give
    an unprivileged process; volumes under the service's data directory.
    """
    var seen = Dict[String, Bool]()
    for i in range(len(containers)):
        ref container = containers[i]
        var unit = container.unit.copy()
        var suffix = String()
        try:
            suffix = UnitName.of(service, unit, False).suffix.copy()
        except e:
            raise ManifestError.container_unit(unit, String(e))
        if suffix != ".service":
            raise ManifestError.container_not_service(unit)
        var in_run = False
        for r in range(len(run)):
            if run[r] == unit:
                in_run = True
        if not in_run:
            raise ManifestError.container_not_run(unit)
        if unit in seen:
            raise ManifestError.duplicate_container(unit)
        seen[unit] = True
        _ports(container)
        _volumes(service, container)


def _ports(container: Container) raises ManifestError:
    for i in range(len(container.ports)):
        var host = container.ports[i].host
        if host < MIN_HOST_PORT or host > 65535:
            raise ManifestError.host_port(container.unit, host)
        var inside = container.ports[i].container
        if inside < 1 or inside > 65535:
            raise ManifestError.container_port(container.unit, inside)


def _volumes(service: String, container: Container) raises ManifestError:
    var dir = "/var/lib/" + service
    for i in range(len(container.volumes)):
        var host = container.volumes[i].host_path.copy()
        try:
            check_path(host)
        except e:
            raise ManifestError.volume_host_path(host, String(e))
        if not is_within(host, dir):
            raise ManifestError.volume_outside(host, dir)
        var inside = container.volumes[i].container_path.copy()
        try:
            check_path(inside)
        except e:
            raise ManifestError.volume_container_path(inside, String(e))


def _installer_bound(field: String, secs: UInt64) raises ManifestError:
    if secs < 1 or secs > MAX_INSTALLER_SECS:
        raise ManifestError.installer_bound(field, secs)


def _installer_bounds(bounds: InstallerBounds) raises ManifestError:
    _installer_bound("stage_secs", bounds.stage_secs)
    _installer_bound("activate_secs", bounds.activate_secs)
    _installer_bound("remove_secs", bounds.remove_secs)
