# =============================================================================
# test_testing_force_helpers.mojo -- the helpers of testing_force that the tests of `force` do not reach: the token of a reply
# that has none, a link that is not there, the calls a log shows, the text of a host picture, and the harness's edit of a force
# journal that misuses it.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/tests/support/force.rs, tested as a harness is: by feeding it what the
# Rust helpers read and asserting what it says. The Rust has no tests of its helpers.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Class, Phase
from hostkeeper_placed.fakes import Event, FsWrite, UnitCall
from hostkeeper_placed.placer import temporary_name
from hostkeeper_steps._sys import join, lstat, mkdir_p, write_private
from hostkeeper_steps.record import RECORD_FILE

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_force import (
    HostState,
    WEB,
    calls,
    corrupt_force_target,
    failed,
    host_state,
    link_of,
    placed_count,
    token_of,
)
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import BASE


def _keep(host: StdHost) raises:
    assert_true(Bool(lstat(host.rig.dir.path)), msg="the host's scratch directory is still there")


# The message `corrupt_force_target` stops the test with when the step record of `web` holds `record`.
def _misuse(host: StdHost, record: String) raises -> String:
    var dir = join(host.state, WEB)
    mkdir_p(dir)
    write_private(join(dir, RECORD_FILE), record.as_bytes())
    try:
        corrupt_force_target(host, WEB, "9.9.9")
    except e:
        return String(e)
    raise Error("corrupt_force_target did not raise")


# Proves the token of a refusal is its token, that of a failed order is its reason, and a success has none. Catches a token_of
# that answers a success with a token, which would let a test of a refusal pass on a reply that was not one.
def test_the_token_of_a_reply_is_the_refusal_token_or_the_failure_reason_or_none() raises:
    var refused = token_of(Reply.refused(Refusal.INVALID_ORDER, "detail"))
    assert_true(Bool(refused))
    assert_equal(refused.value(), "invalid_order")
    var reason = token_of(failed(Phase.BEFORE_COMMIT, Class.RELEASE, "package_digest_mismatch"))
    assert_true(Bool(reason))
    assert_equal(reason.value(), "package_digest_mismatch")
    assert_false(Bool(token_of(succeeded())))


# Proves a link that is not there is none, and a link that is there names its version. Catches a link_of that raises on a host
# with no packages, or answers with the path.
def test_a_link_that_is_not_there_is_none() raises:
    var host = StdHost.new("force-helpers-link")
    assert_false(Bool(link_of(host, WEB, "current")))
    host.add(WEB, "1.0.0")
    var current = link_of(host, WEB, "current")
    assert_true(Bool(current))
    assert_equal(current.value(), String(BASE))
    assert_false(Bool(link_of(host, WEB, "nothing")))
    _keep(host)


# Proves `calls` names the removal of a path and the link made at a path, leaves out a link under a temporary name, names the
# rename of `current` as `switch` and no other rename, and lists the stop, start and reload of the service manager in order but
# not a query of it or a note. Catches a call dropped from, or invented in, the picture a force test compares.
def test_the_calls_of_a_log_name_unlinks_and_links_and_leave_out_the_rest() raises:
    var host = StdHost.new("force-helpers-calls")
    var log = host.placed_log.log()
    log.clear()
    log.push(Event.unit(UnitCall.stop("web.service")))
    log.push(Event.fs(FsWrite.remove("/units/web.service")))
    log.push(Event.fs(FsWrite.symlink("/v/web.service", "/units/web.service")))
    log.push(Event.fs(FsWrite.symlink("/v", "/packages/web/" + temporary_name("owner"))))
    log.push(Event.fs(FsWrite.rename("/packages/web/tmp", "/packages/web/previous")))
    log.push(Event.fs(FsWrite.rename("/packages/web/tmp", "/packages/web/current")))
    log.push(Event.unit(UnitCall.daemon_reload()))
    log.push(Event.unit(UnitCall.is_active("web.service")))
    log.push(Event.mark("a note"))
    log.push(Event.unit(UnitCall.start("web.service")))
    var expected = List[String]()
    expected.append("stop web.service")
    expected.append("unlink /units/web.service")
    expected.append("link /units/web.service")
    expected.append("switch")
    expected.append("reload")
    expected.append("start web.service")
    assert_equal(calls(host), expected)
    assert_equal(placed_count(host), 10)
    _keep(host)


# Proves a host picture writes `None` or `Some(version)` for each link, the count of its links, its placed record and its active
# units, then each link and each active unit on a line of its own, and that two pictures of one host are equal. Catches a picture
# whose text hides a difference, which a failing comparison would then show as two equal texts.
def test_a_host_picture_writes_its_parts_and_each_link_and_unit() raises:
    var links = List[String]()
    links.append("units/a -> /v/a")
    var active = List[String]()
    active.append("web.service")
    var state = HostState(Optional[String]("1.0.0"), Optional[String](), links^, String("{}"), active^)
    assert_equal(
        String(state),
        "HostState { current: Some(1.0.0), previous: None, links: 1, placed: {}, active: 1 }"
        + "\n  link units/a -> /v/a\n  active web.service",
    )
    var copy = state.copy()
    assert_equal(copy, state)
    copy.placed = "{ }"
    assert_true(copy != state)

    var host = StdHost.new("force-helpers-state")
    host.add(WEB, "1.0.0")
    var read = host_state(host)
    var current = read.current.copy()
    assert_true(Bool(current))
    assert_equal(current.value(), String(BASE))
    assert_true(String(read).startswith("HostState { current: Some(" + String(BASE) + ")"))
    assert_equal(host_state(host), read)
    _keep(host)


# Proves the harness's edit of a force journal stops the test, with the text of what is missing, when the record has no force
# journal, when the journal has no target version, and when the target version is not a string. Catches an edit that writes a
# record the test did not mean, which would make a resume test pass or fail on the wrong record.
def test_editing_a_record_that_has_no_force_target_stops_the_test_with_what_is_missing() raises:
    var host = StdHost.new("force-helpers-corrupt")
    assert_equal(_misuse(host, "{}"), "the record of web has no force journal")
    assert_equal(_misuse(host, '{"force": {}}'), "the force journal of web has no target_version")
    assert_equal(
        _misuse(host, '{"force": {"target_version": 5}}'),
        "the target_version of the force journal of web is no string",
    )
    _keep(host)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
