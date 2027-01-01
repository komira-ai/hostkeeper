# =============================================================================
# test_repository_pkg_steps.mojo -- the steps of the repository installer for a `macos-pkg` entry, as far as they run no tool: the
# ports the host gives, the order made of an entry, the order that removes a service, the version directories kept, and a removal of
# a service with no record.
# =============================================================================
#
# The port of the `macos-pkg` arms of `stage`, `activate_installed`, `remove` and `drift` of crates/hostkeeper-daemon/src/
# repository.rs that run no `installer` or `pkgutil` (the Rust runs the rest on a Mac, in the `macos-test` job of release.yml).
#
# Deviations from the Rust: the Mac's `Host` is a scratch directory under which the tools are files, so the ports exist on any
# machine; the steps that run a tool (`activate`, a removal that has a record) are the Mac's tests, not these.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName, Version
from hostkeeper_install.host import Host, Ids
from hostkeeper_install.macos_record import PkgRecord
from hostkeeper_install.macos_signers import parse as parse_signers
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_proto.release import Blob, Container, InstallerBounds, Location, Manifest, Param, Place, Target
from hostkeeper_steps._sys import join, mkdir_p

from hostkeeper_hook import Verdict
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_stage import stage, stage_failed
from hostkeeper_daemon.macos_pkg import MacosPkgPorts, NO_MACOS_PKG
from hostkeeper_daemon.repository_verdict import Native
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository_parts import RepositoryParts
from hostkeeper_daemon.repository_pkg import (
    activate_pkg,
    drift_pkg,
    holds_pkg,
    kept,
    replaced,
    pkg_order,
    pkg_ports,
    remove_pkg,
    removal_order,
    version_path,
)
from hostkeeper_daemon.repository_records import PkgPlacedRecords, placer_of, records_of
from hostkeeper_daemon.target import write as write_target
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_repository_unit import RepoHost, entry


def _ports(root: String) raises -> MacosPkgPorts:
    var signers = parse_signers(
        'signers = ["0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"]\n'.as_bytes()
    )
    return MacosPkgPorts(Host(root, Ids.mac()), signers^)


# Proves the installer's ports are the ones the host's repository ports hold: refused with `NO_MACOS_PKG` as an `io_error` on a host
# with none, and the ports themselves on one with them. Catches a host with no installer that goes on, or ports of another host.
def test_the_ports_are_the_ones_the_repository_ports_hold_or_a_refusal() raises:
    var host = RepoHost[NoHook]("repo-pkg-ports", NoHook())
    var refused = String()
    try:
        _ = pkg_ports(host.repository.parts)
    except failure:
        assert_true(failure.reason() == Reason.IO_ERROR)
        refused = failure.detail()
    assert_equal(refused, String(NO_MACOS_PKG))
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var found = pkg_ports(host.repository.parts)
    assert_equal(found.host.root(), host.root())


# Proves the order of an entry whose digest is no SHA-256 is refused as `order_invalid`, naming the digest. Catches an order made
# for a package nothing can verify.
def test_an_entry_whose_digest_is_no_sha256_is_an_invalid_order() raises:
    var refused = String()
    var reason = Reason.IO_ERROR
    var version = Version.parse("1.0.0")
    try:
        _ = pkg_order(name("web"), version, entry("macos-pkg"))
    except failure:
        reason = failure.reason()
        refused = failure.detail()
    assert_true(reason == Reason.ORDER_INVALID)
    assert_equal(refused, "the entry's digest is no SHA-256")


# Proves the order that removes a service is none when no record names it, and from a record with an entry that has no manifest it
# holds the record's identifier and version and the same bound for each step. Catches a removal of a service nothing installed, or one
# whose bounds are zero.
def test_the_order_that_removes_a_service_is_made_from_its_record() raises:
    var host = RepoHost[NoHook]("repo-pkg-removal-order", NoHook())
    var parts = host.repository.parts.copy()
    assert_false(Bool(removal_order(parts, name("web"), entry("macos-pkg"))))
    mkdir_p(join(host.root(), "placed"))
    records_of(parts).save_pkg(name("web"), PkgRecord("dev.example.webapp", "1.2.3"))
    var order = removal_order(parts, name("web"), entry("macos-pkg"))
    assert_true(Bool(order))
    assert_equal(order.value().identifier, "dev.example.webapp")
    assert_equal(order.value().version.as_str(), "1.2.3")
    assert_equal(order.value().bounds.stage, order.value().bounds.activate)
    assert_equal(order.value().bounds.activate, order.value().bounds.remove)
    assert_true(order.value().bounds.remove > 0)
    assert_equal(len(order.value().run), 0)


# Proves a service with no record is removed by doing nothing (no tool is run, nothing is changed), where the host has the ports; and
# a host without them refuses even that. Catches a removal that runs a tool for a service nothing installed.
def test_a_service_with_no_record_is_already_removed() raises:
    var host = RepoHost[NoHook]("repo-pkg-remove-none", NoHook())
    var refused = Optional[Reason]()
    try:
        remove_pkg(host.repository.parts, name("web"), entry("macos-pkg"))
    except failure:
        refused = Optional[Reason](failure.reason())
    assert_true(Bool(refused))
    assert_true(refused.value() == Reason.IO_ERROR)
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    remove_pkg(host.repository.parts, name("web"), entry("macos-pkg"))
    assert_equal(len(host.log.events()), 0)


# Proves a version directory is the service's directory under the packages directory, that a directory staged for another installer
# (or never staged) does not hold a package, and that with no `current` and no `previous` link no version is kept. Catches a version
# directory built outside the packages directory and a directory of another installer being treated as the `.pkg`'s.
def test_the_version_directories_are_under_the_packages_directory_and_none_is_kept_without_links() raises:
    var host = RepoHost[NoHook]("repo-pkg-kept", NoHook())
    var parts = host.repository.parts.copy()
    var dir = version_path(parts, name("web"), "1.0.0")
    assert_equal(dir, join(join(parts.ports.packages_dir, "web"), "1.0.0"))
    mkdir_p(dir)
    assert_false(holds_pkg(dir))
    assert_equal(len(kept(parts, name("web"))), 0)


# Proves the stage of a `macos-pkg` entry is the stage's failure and not a package-manager order: on a host with no ports it is the
# `io_error` of `NO_MACOS_PKG`, and on one with ports an entry whose digest is no SHA-256 is `order_invalid`, each before anything
# is fetched or written to the packages directory. Catches a `.pkg` entry staged by the apt steps, or fetched before it is checked.
def test_the_stage_of_a_pkg_entry_fails_before_it_fetches() raises:
    var host = RepoHost[NoHook]("repo-pkg-stage", NoHook())
    var parts = host.repository.parts.copy()
    var native = Native.macos_pkg()
    var version = Version.parse("1.0.0")
    var no_ports = Reply.finished(Verdict.succeeded(False), Optional[String]())
    try:
        _ = stage(parts, native, name("web"), version, entry("macos-pkg"))
    except reply:
        no_ports = reply^
    assert_equal(no_ports, stage_failed(parts, name("web"), Failure(Reason.IO_ERROR, String(NO_MACOS_PKG))))
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var invalid = Reply.finished(Verdict.succeeded(False), Optional[String]())
    try:
        _ = stage(host.repository.parts, native, name("web"), version, entry("macos-pkg"))
    except reply:
        invalid = reply^
    assert_equal(
        invalid,
        stage_failed(
            host.repository.parts,
            name("web"),
            Failure(Reason.ORDER_INVALID, "the entry's digest is no SHA-256"),
        ),
    )


comptime DIGEST = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


# A `macos-pkg` entry for the package `dev.example.webapp` with a manifest that runs no job and bounds each step.
def _pkg_entry(run: List[String] = List[String]()) -> Target:
    var manifest = Manifest(
        Optional[String]("dev.example.webapp"),
        None,
        run.copy(),
        Optional[String](),
        List[Place](),
        Dict[String, Param](),
        "",
        List[Container](),
        Optional[InstallerBounds](InstallerBounds(UInt64(60), UInt64(120), UInt64(30))),
        None,
    )
    return Target(
        "macos-pkg",
        List[Location](),
        String(DIGEST),
        UInt64(1),
        Optional[Blob](),
        Optional[Manifest](manifest^),
        Optional[String](),
        Optional[String](),
    )




def _pkg_records[P: DaemonPorts](parts: RepositoryParts[P]) -> PkgPlacedRecords[P.Files, P.Units]:
    return PkgPlacedRecords[P.Files, P.Units](records_of(parts))


# Proves the installer's records are `placed.json`'s `installed` entries: a record saved for a service is read back (the identifier,
# the version, the pending mark), is held by that service and by no other, and a service with no entry has none. Catches a record
# that is lost between a save and a load, or one claimed by two services.
def test_the_installers_records_are_the_installed_entries_of_placed_json() raises:
    var host = RepoHost[NoHook]("repo-pkg-records", NoHook())
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var records = _pkg_records(host.repository.parts)
    mkdir_p(join(host.root(), "placed"))
    assert_false(Bool(records.load(name("web"))))
    var saved = PkgRecord("dev.example.webapp", "2.0.0")
    saved.pending = True
    records.save(name("web"), saved)
    var found = records.load(name("web"))
    assert_true(Bool(found))
    assert_equal(found.value().identifier, "dev.example.webapp")
    assert_equal(found.value().version, "2.0.0")
    assert_true(found.value().pending)
    assert_false(Bool(records.holder("dev.example.webapp", name("web"))))
    var holder = records.holder("dev.example.webapp", name("other"))
    assert_true(Bool(holder))
    assert_equal(holder.value().as_str(), "web")
    assert_false(Bool(records.holder("dev.other", name("other"))))


# Proves an activate of a version the host cannot install fails as the installer's failure and leaves `current` where it was, and
# that one that succeeds switches it: the two go together. Catches a switch of `current` to a version whose package did not install.
def test_a_pkg_activate_switches_current_only_when_the_installer_succeeded() raises:
    var host = RepoHost[NoHook]("repo-pkg-activate", NoHook())
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var parts = host.repository.parts.copy()
    mkdir_p(join(host.root(), "placed"))
    var version = Version.parse("1.0.0")
    var dir = version_path(parts, name("web"), "1.0.0")
    var failed = False
    try:
        activate_pkg(parts, name("web"), version, dir, _pkg_entry())
    except failure:
        failed = True
        assert_true(String(failure.detail()) != String(NO_MACOS_PKG))
    var current = placer_of(parts).current("web")
    assert_equal(Bool(current), not failed)


# Proves a removal of a service that has a record clears the record only when the installer removed it. Catches a record dropped for
# a package still installed.
def test_a_pkg_removal_clears_the_record_only_when_the_installer_removed_it() raises:
    var host = RepoHost[NoHook]("repo-pkg-remove", NoHook())
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var parts = host.repository.parts.copy()
    mkdir_p(join(host.root(), "placed"))
    records_of(parts).save_pkg(name("web"), PkgRecord("dev.example.webapp", "1.0.0"))
    var failed = False
    try:
        remove_pkg(parts, name("web"), entry("macos-pkg"))
    except failure:
        failed = True
        assert_true(String(failure.detail()) != String(NO_MACOS_PKG))
    assert_equal(Bool(records_of(parts).load_pkg(name("web"))), failed)


# Proves the drift of a `macos-pkg` service is read from the host's receipt and the record, with no tool run: no record and no
# receipt is no drift, a record of a version with no receipt on the host is a drift that found nothing and recorded the version,
# and a pending record is none. Catches a drift reported for a package nothing installed, or hidden for one that is gone.
def test_a_pkg_drift_is_the_receipt_against_the_record() raises:
    var host = RepoHost[NoHook]("repo-pkg-drift", NoHook())
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var parts = host.repository.parts.copy()
    mkdir_p(join(host.root(), "placed"))
    assert_false(Bool(drift_pkg(parts, name("web"), _pkg_entry())))
    records_of(parts).save_pkg(name("web"), PkgRecord("dev.example.webapp", "1.0.0"))
    var drift = drift_pkg(parts, name("web"), _pkg_entry())
    assert_true(Bool(drift))
    assert_false(Bool(drift.value().found))
    assert_equal(drift.value().recorded.value(), "1.0.0")
    var pending = PkgRecord("dev.example.webapp", "1.0.0")
    pending.pending = True
    records_of(parts).save_pkg(name("web"), pending)
    assert_false(Bool(drift_pkg(parts, name("web"), _pkg_entry())))


# Proves the version `current` names is kept when it was staged for a `macos-pkg` entry, and is the one an activate of another
# version replaces, with the jobs its manifest ran; that the same version is not replaced by itself; that a version staged for no
# such entry is neither; and that a label of its manifest that is no job label is the installer's failure. Catches a version dropped
# from the files a removal takes away, or a replaced version whose jobs are not stopped.
def test_the_current_version_of_a_pkg_service_is_kept_and_is_the_one_replaced() raises:
    var host = RepoHost[NoHook]("repo-pkg-current", NoHook())
    var parts = host.repository.parts.copy()
    mkdir_p(join(host.root(), "placed"))
    var dir = version_path(parts, name("web"), "1.0.0")
    mkdir_p(dir)
    var jobs = List[String]()
    jobs.append("dev.example.webapp")
    write_target(dir, _pkg_entry(jobs))
    assert_true(holds_pkg(dir))
    assert_true(placer_of(parts).switch_current(name("web"), Version.parse("1.0.0")))
    var found = kept(parts, name("web"))
    assert_equal(len(found), 1)
    assert_equal(found[0], dir)
    var replacing = replaced(parts, name("web"), Version.parse("2.0.0"))
    assert_true(Bool(replacing))
    assert_equal(replacing.value().dir, dir)
    assert_equal(len(replacing.value().run), 1)
    assert_equal(replacing.value().run[0].as_str(), "dev.example.webapp")
    assert_false(Bool(replaced(parts, name("web"), Version.parse("1.0.0"))))

    var bad = version_path(parts, name("bad"), "1.0.0")
    mkdir_p(bad)
    var wrong = List[String]()
    wrong.append("not a label")
    write_target(bad, _pkg_entry(wrong))
    assert_true(placer_of(parts).switch_current(name("bad"), Version.parse("1.0.0")))
    var refused = Optional[Reason]()
    var next = Version.parse("2.0.0")
    try:
        _ = replaced(parts, name("bad"), next)
    except failure:
        refused = Optional[Reason](failure.reason())
    assert_true(Bool(refused))
    assert_true(refused.value() == Reason.MANIFEST_INVALID)

    var plain = version_path(parts, name("plain"), "1.0.0")
    mkdir_p(plain)
    write_target(plain, entry("tarball"))
    assert_true(placer_of(parts).switch_current(name("plain"), Version.parse("1.0.0")))
    assert_false(Bool(replaced(parts, name("plain"), Version.parse("2.0.0"))))
    assert_equal(len(kept(parts, name("plain"))), 0)


# Proves the order that removes a service whose record there is and whose entry has a manifest is the entry's own order (its jobs,
# its bounds), and a pending record with a current version is no drift. Catches a removal that ignores the bounds the release gave.
def test_a_removal_with_a_manifest_uses_the_entrys_order_and_a_pending_record_is_no_drift() raises:
    var host = RepoHost[NoHook]("repo-pkg-manifest-order", NoHook())
    host.repository.parts.ports = host.repository.parts.ports^.with_macos_pkg(_ports(host.root()))
    var parts = host.repository.parts.copy()
    mkdir_p(join(host.root(), "placed"))
    var jobs = List[String]()
    jobs.append("dev.example.webapp")
    var wanted = _pkg_entry(jobs)
    records_of(parts).save_pkg(name("web"), PkgRecord("dev.example.webapp", "1.2.3"))
    var order = removal_order(parts, name("web"), wanted)
    assert_true(Bool(order))
    assert_equal(order.value().bounds.stage, UInt64(60))
    assert_equal(order.value().bounds.activate, UInt64(120))
    assert_equal(order.value().bounds.remove, UInt64(30))
    assert_equal(len(order.value().run), 1)
    var dir = version_path(parts, name("web"), "1.2.3")
    mkdir_p(dir)
    assert_true(placer_of(parts).switch_current(name("web"), Version.parse("1.2.3")))
    var pending = PkgRecord("dev.example.webapp", "1.2.3")
    pending.pending = True
    records_of(parts).save_pkg(name("web"), pending)
    assert_false(Bool(drift_pkg(parts, name("web"), wanted)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
