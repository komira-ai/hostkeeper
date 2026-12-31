# =============================================================================
# testing_archive.mojo -- what the tests of the unit paths an archive version left share: the archive's `paths` in `placed.json`,
# links in the rig's unit directory, a host that moved hostkeeper from its archive to its `.deb`, and a host that runs `web`
# natively.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/tests/archive_units.rs (`archive_target`, `seed_paths`, `entry`, `paths_of`,
# `link`, `moved_hostkeeper`, `native_web`, `activate_through`, `failing`, `deferred`). Like the other `testing_*` modules it is
# library code of the package, since a Mojo test cannot share a helper file with another test; no production module imports it.
#
# Deviations from the Rust:
#   * `seed_paths` adds one path at a time (`seed_path`), and `entry` is the JSON text of the entry; `paths_of` is the canonical
#     JSON text of the `paths` member (`paths_text`), `paths_absent` says that `placed.json` has no such key, and `kind_at` is
#     `paths_of(rig)[path]["kind"]` as JSON text (a string in its quotes).
#   * `Some(x)` / `None` of an `Option<OwnActivate>` are read by `expect_ended` and `deferred`, which fail the test with the
#     value they found where the Rust `assert_eq!` and `panic!` print it.
#   * `install_of` and `update_of` of `support_apt::seen` are `web_install` and `web_update` (the names of
#     `testing_apt_services` are the other helpers of the Rust `support_apt::services`).
# =============================================================================

from json import JsonValue, parse_json_value
from std.testing import assert_equal

from hostkeeper_placed.fakes import Event, FaultFs, Log, UnitCall
from hostkeeper_proto.agent import Order
from hostkeeper_steps._sys import mkdir_p, read_text, readlink, symlink
from hostkeeper_steps.layout import Settled

from hostkeeper_daemon.own_package_rules import OwnActivate
from hostkeeper_daemon.selfupdate_start import activate_own_package, settle_self_update
from hostkeeper_daemon.testing_apt import APT_SERVICE, StdApt, apt_entry, package
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_launcher import AptHook
from hostkeeper_daemon.testing_native import NativeRig, V1, V2, install_hk
from hostkeeper_daemon.testing_orders import install_order, update_order, with_entry
from hostkeeper_daemon.testing_rig import Rig
from hostkeeper_daemon.testing_selfupdate import HK, awaiting, selfupdate_pv

comptime HK_UNIT = "/units/hostkeeper.service"
"""Hostkeeper's unit link, as the archive version left it in the rig's unit directory."""
comptime HK_WANTS = "/units/multi-user.target.wants/hostkeeper.service"
"""Its `WantedBy=` link."""


def archive_target(service: String, file: String) -> String:
    """The archive's link target of `service`'s unit `file`, under the rig's packages directory."""
    return "/packages/" + service + "/current/units/" + file


def entry(service: String, kind: String, link_target: String) -> String:
    """One entry of `paths` as the release before the native installers wrote it, as JSON text."""
    return (
        '{"service":"'
        + service
        + '","version":"0.1.240","kind":"'
        + kind
        + '","state":"placed","link_target":"'
        + link_target
        + '"}'
    )


def seed_path(rig: Rig[AptHook], path: String, entry_text: String) raises:
    """Adds `path` with the entry `entry_text` to the `paths` of `placed.json`, which is made when there is none."""
    var record = rig.placed_record()
    var paths = JsonValue.empty_object()
    var found = record.extra_value("paths")
    if found and found.value().is_object():
        paths = found.value().copy()
    paths.set_member(path, parse_json_value(entry_text))
    record.set_extra("paths", paths^)
    rig.save_placed(record)


def paths_text(rig: Rig[AptHook]) raises -> String:
    """The `paths` of `placed.json`, as compact JSON with the members of every object in the byte order of their names; raises
    when the record has no such key."""
    var value = parse_json_value(read_text(rig.placed_record_path()))
    if not value.has("paths"):
        raise Error("placed.json has no paths: " + value.serialize())
    return value.get("paths").serialize()


def paths_absent(rig: Rig[AptHook]) raises -> Bool:
    """Whether `placed.json` has no `paths` key."""
    return not rig.placed_record().extra_value("paths")


def kind_at(rig: Rig[AptHook], path: String) raises -> String:
    """The `kind` of the entry of `path` in the `paths` of `placed.json`, as JSON text (a string, in its quotes)."""
    var value = parse_json_value(read_text(rig.placed_record_path()))
    return value.get("paths").get(path).get("kind").serialize()


def link_at(rig: Rig[AptHook], target: String, at: String) raises:
    """Makes a link at the rig's host path `at` to `target`."""
    var disk = rig.host_path(at)
    mkdir_p(String(disk[byte = 0 : disk.rfind("/").or_else(-1)]))
    symlink(target, disk)


def link_of(rig: Rig[AptHook], at: String) -> Optional[String]:
    """What the link at the rig's host path `at` points to; none when there is no link."""
    try:
        return Optional[String](readlink(rig.host_path(at)))
    except:
        return Optional[String]()


def moved_hostkeeper(name: String) raises -> NativeRig:
    """A host that ran hostkeeper `V1` from its archive and whose new binary `V2`, installed from its `.deb`, confirmed itself and
    owes the `activate` of its package; `placed.json` still lists the archive's unit and `WantedBy=` link, and the unit link
    dangles, as the move left it."""
    var nr = NativeRig.new(name)
    nr.host.set_installed(HK, selfupdate_pv(V1), "i", False)
    var first = nr.start(V1)
    first^.end()
    var pin = nr.publish(V2)
    assert_equal(nr.daemon_at(V1).order(install_hk(V2, pin, 1)), awaiting(False))
    var second = nr.daemon_at(V2)
    assert_equal(settle_self_update(second.ctx), Settled.CONFIRMED)
    var target = archive_target(HK, "hostkeeper.service")
    seed_path(nr.rig, HK_UNIT, entry(HK, "unit", target))
    seed_path(nr.rig, HK_WANTS, entry(HK, "wants_link", HK_UNIT))
    link_at(nr.rig, target, HK_UNIT)
    link_at(nr.rig, HK_UNIT, HK_WANTS)
    return nr^


def web_install(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to install `web` at `version` from `package_version`, pinned to `pin`."""
    return with_entry(
        install_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin)
    )


def web_update(version: String, package_version: String, pin: String, order_try: UInt64) -> Order:
    """The order to update `web` to `version` from `package_version`, pinned to `pin`."""
    return with_entry(update_order(String(APT_SERVICE), version, pin, order_try), apt_entry(package_version, pin))


def native_web(name: String) raises -> StdApt:
    """A host that runs `web` natively at 2.0.0, installed by an order through `apt`."""
    var apt = StdApt.new(name)
    var pin = apt.publish(package("2.0.0"))
    var daemon = apt.daemon()
    assert_equal(daemon.order(web_install("2.0.0", "2.0.0", pin, 1)), succeeded())
    return apt^


def activate_through(nr: NativeRig, fs: FaultFs) raises -> Tuple[Optional[OwnActivate], UInt64]:
    """The `activate` hostkeeper's new binary owes on a `moved_hostkeeper` host, its placement through `fs`, and the writes `fs`
    counted."""
    var daemon = nr.daemon_with_fs(V2, fs)
    var ended = activate_own_package(daemon.ctx)
    return Tuple[Optional[OwnActivate], UInt64](ended^, fs.writes())


def failing(nr: NativeRig, n: UInt64) -> FaultFs:
    """A filesystem over `nr`'s root whose `n`-th write and every later one fail."""
    return FaultFs.failing_at(nr.root(), n, Log())


def deferred(ended: Optional[OwnActivate]) raises -> Tuple[String, String]:
    """The reason and the detail of an `activate` that is tried again; raises on any other end."""
    if not ended:
        raise Error("not deferred: nothing waited")
    if ended.value().kind != OwnActivate.DEFERRED:
        raise Error("not deferred: " + String(ended.value()))
    return Tuple[String, String](ended.value().reason.copy(), ended.value().detail.copy())


def expect_ended(ended: Optional[OwnActivate], want: OwnActivate) raises:
    """Fails the test unless the `activate` ended as `want`."""
    if not ended:
        raise Error("the activate did not run; wanted " + String(want))
    if ended.value() != want:
        raise Error("the activate ended " + String(ended.value()) + "; wanted " + String(want))


def reloads(rig: Rig[AptHook]) -> Int:
    """How many times the placement log shows the service manager reloaded."""
    var count = 0
    for event in rig.placed_log.log().events():
        if event.kind == Event.UNIT and event.call.kind == UnitCall.DAEMON_RELOAD:
            count += 1
    return count
