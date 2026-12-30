# =============================================================================
# test_testing_repository_unit_misuse.mojo -- what the helpers of testing_repository_unit say when a test uses them wrongly: the
# `*_error` helpers that expect the call to fail, and `ended`, that expects the step to end in the switch with an exit and a reason.
# =============================================================================
#
# Not a port: the Rust helpers `expect_err` and `ended` stop the test with a panic message, which is what these helpers raise. Each
# test misuses a helper (a call that succeeds where the helper wants an error, a switch error that is not the end it wants) and asserts
# the text it raises by exact equality, so that a harness that passes on a call that did not fail is caught.
#
# Not ported: none.
#
# The calls that succeed are real ones: a record saved on a scratch host, an apt version staged and activated on the apt rig's fake
# package manager, a purge of a package nothing recorded, and the switch back of a first install. `testing_apt.apt_entry` names the
# package and its pin; `testing_repository_unit.apt_entry` is the entry that names neither.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config.names import Version
from hostkeeper_proto.release import Target
from hostkeeper_steps.launcher import StepExit
from hostkeeper_steps.switch import SwitchError

from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.repository import Repository
from hostkeeper_daemon.repository_switch import BackTo
from hostkeeper_daemon.repository_verdict import Native, backend_of_entry
from hostkeeper_daemon.testing_apt import StdApt, apt_entry as pinned_entry, package
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_repository_unit import (
    Host,
    RepoHost,
    activate_error,
    activate_version_error,
    apt_entry,
    back_error,
    clear_error,
    drift_error,
    ended,
    holder_error,
    load_error,
    order,
    record,
    remove_error,
    save_error,
)


# The version directory of `service` at `version` staged for `wanted` by the repository installer, which no one activated.
def _staged[
    P: DaemonPorts
](repository: Repository[P], service: String, version: String, wanted: Target) raises -> String:
    var backend = backend_of_entry(wanted)
    if not backend:
        raise Error("an entry with a backend")
    var staged = repository.stage(Native.repository(backend.value()), name(service), Version.parse(version), wanted)
    return staged.dir()


# A switch error that ended the step with `code` and the last line `line`.
def _ended_with(code: Optional[Int], line: Optional[String]) -> SwitchError:
    return SwitchError.ended(StepExit(code, line.copy(), List[String]()))


# Proves the helpers of the records say which helper was used wrongly when the call they wanted to fail succeeded: a load of a service
# with no record, a save, a clear of the record saved, and a holder read. Catches a harness whose expected error is an error of the
# test only by chance of what it was called on.
def test_a_record_helper_says_so_when_the_call_it_expected_to_fail_succeeds() raises:
    var host = Host("tru-records")
    var said = String()
    try:
        _ = load_error(host.records, name("web"))
    except e:
        said = String(e)
    assert_equal(said, "a record error from load, got Ok")
    said = String()
    try:
        _ = save_error(host.records, name("web"), record("1.0.0"))
    except e:
        said = String(e)
    assert_equal(said, "a record error from save, got Ok")
    said = String()
    try:
        _ = clear_error(host.records, name("web"))
    except e:
        said = String(e)
    assert_equal(said, "a record error from clear, got Ok")
    said = String()
    try:
        _ = holder_error(host.records, "web-pkg", name("api"))
    except e:
        said = String(e)
    assert_equal(said, "a record error from holder, got Ok")
    assert_true(host.scratch.path.byte_length() > 0, "the scratch host is kept to here")


# Proves `remove_error` says so when the purge succeeded: the purge of an apt service that records no package. Catches a harness
# that takes a purge that went through for a failure.
def test_remove_error_says_so_when_the_purge_succeeds() raises:
    var host = RepoHost[NoHook]("tru-remove", NoHook())
    var said = String()
    try:
        _ = remove_error(host.repository, name("web"), apt_entry(None))
    except e:
        said = String(e)
    assert_equal(said, "a failure from remove, got Ok")
    assert_true(host.root().byte_length() > 0, "the host is kept to here")


# Proves `activate_version_error` and `drift_error` say so when an apt version staged on the rig activates, and when the package it
# installed shows no drift. Catches a harness that reports a switch that went through as an error of the switch.
def test_activate_version_error_and_drift_error_say_so_when_the_call_succeeds() raises:
    var apt = StdApt.new("tru-activate-version")
    var daemon = apt.daemon()
    var pin = apt.publish(package("2.0.0-1"))
    var wanted = pinned_entry("2.0.0-1", pin)
    var repository = daemon.ctx.repository()
    var dir = _staged(repository, "web", "2.0.0", wanted)
    var said = String()
    var version = Version.parse("2.0.0")
    try:
        _ = activate_version_error(repository, name("web"), version, dir, wanted)
    except e:
        said = String(e)
    assert_equal(said, "a switch error from activate_version, got Ok")
    said = String()
    try:
        _ = drift_error(repository, name("web"), wanted)
    except e:
        said = String(e)
    assert_equal(said, "a failure from drift, got Ok")
    assert_true(apt.rig.dir.path.byte_length() > 0, "the rig is kept to here")


# Proves `activate_error` says so when the order's staged version activates: the order of 2.0.0 whose directory the repository
# installer staged. Catches a harness that reports an activate that went through as an error of the activate.
def test_activate_error_says_so_when_the_order_activates() raises:
    var apt = StdApt.new("tru-activate")
    var daemon = apt.daemon()
    var pin = apt.publish(package("2.0.0-1"))
    var wanted = pinned_entry("2.0.0-1", pin)
    var repository = daemon.ctx.repository()
    _ = _staged(repository, "web", "2.0.0", wanted)
    var update = order(apt.rig.dir.path, "web", "2.0.0")
    var said = String()
    try:
        _ = activate_error(repository, update, wanted)
    except e:
        said = String(e)
    assert_equal(said, "a switch error from activate, got Ok")
    assert_true(apt.rig.dir.path.byte_length() > 0, "the rig is kept to here")


# Proves `back_error` says so when the switch back succeeds: to a previous version staged on the rig, and for a first install, whose
# purge records nothing. Catches a harness that reports a rollback that went through as an error of the rollback.
def test_back_error_says_so_when_the_switch_back_succeeds() raises:
    var apt = StdApt.new("tru-back")
    var daemon = apt.daemon()
    var pin = apt.publish(package("1.0.0-1"))
    var previous = pinned_entry("1.0.0-1", pin)
    var repository = daemon.ctx.repository()
    var dir = _staged(repository, "web", "1.0.0", previous)
    var update = order(apt.rig.dir.path, "web", "2.0.0")
    var said = String()
    var back_to = Optional[BackTo](BackTo(Version.parse("1.0.0"), dir.copy(), previous.copy()))
    try:
        _ = back_error(repository, update, previous, back_to^)
    except e:
        said = String(e)
    assert_equal(said, "a switch error from back, got Ok")

    var host = RepoHost[NoHook]("tru-back-first", NoHook())
    var first = order(host.root(), "web", "2.0.0")
    said = String()
    try:
        _ = back_error(host.repository, first, apt_entry(None), Optional[BackTo]())
    except e:
        said = String(e)
    assert_equal(said, "a switch error from back, got Ok")
    assert_true(apt.rig.dir.path.byte_length() > 0, "the rig is kept to here")


# Proves `ended` raises, with a text that says what was wrong, for a switch error that is no end of the step, an end with no exit
# code or another code, an end with no last line, an end whose report names another reason or none, and that it accepts the end it
# was asked for. Catches an `ended` that passes on a step that ended for another reason, or on a failure that is no end at all.
def test_ended_says_what_was_wrong_with_a_switch_error_that_is_not_the_wanted_end() raises:
    var failed = SwitchError.failed("the unit did not stop")
    var said = String()
    try:
        ended(failed, 75, "busy")
    except e:
        said = String(e)
    assert_equal(said, "not ended: the unit did not stop")

    var no_code = _ended_with(Optional[Int](), Optional[String]('{"reason":"busy"}'))
    said = String()
    try:
        ended(no_code, 75, "busy")
    except e:
        said = String(e)
    assert_equal(said, "not the exit 75: " + String(no_code))

    var other_code = _ended_with(Optional[Int](1), Optional[String]('{"reason":"busy"}'))
    said = String()
    try:
        ended(other_code, 75, "busy")
    except e:
        said = String(e)
    assert_equal(said, "not the exit 75: " + String(other_code))

    var no_line = _ended_with(Optional[Int](75), Optional[String]())
    said = String()
    try:
        ended(no_line, 75, "busy")
    except e:
        said = String(e)
    assert_equal(said, "a step with no last line: " + String(no_line))

    var other_reason = _ended_with(Optional[Int](75), Optional[String]('{"reason":"locked"}'))
    said = String()
    try:
        ended(other_reason, 75, "busy")
    except e:
        said = String(e)
    assert_equal(said, 'the reason "locked", not busy')

    var no_reason = _ended_with(Optional[Int](75), Optional[String]("{}"))
    said = String()
    try:
        ended(no_reason, 75, "busy")
    except e:
        said = String(e)
    assert_equal(said, "no member reason in {}")

    ended(_ended_with(Optional[Int](75), Optional[String]('{"reason":"busy"}')), 75, "busy")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
