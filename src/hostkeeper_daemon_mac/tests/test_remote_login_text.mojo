# =============================================================================
# test_remote_login_text.mojo -- the probe's cuts, its newest lines, which lines of the power log it reads, and the bound that
# keeps it inside a heartbeat; the documented constants, places and programs.
# =============================================================================
#
# The port of the text tests of crates/hostkeeper-daemon/tests/remote_login_probe.rs: a_text_is_cut_at_the_limit_on_a_character_boundary,
# only_sleep_and_wake_events_of_the_power_log_are_kept, the_newest_lines_that_fit_are_kept_in_order,
# a_tail_is_cut_from_its_start_on_a_character_boundary, a_probe_over_its_budget_loses_its_log_first_and_keeps_its_newest_lines
# and the_host_places_are_the_documented_ones.
#
# Deviations from the Rust: the places are the port of sshd's and not a socket address (see the module); a line whose 26th byte
# is inside a character is not an event (the Rust slices it and panics).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_launchd.launchctl import LAUNCHCTL
from hostkeeper_link.probe import ProbeStep, RemoteLoginProbe

from hostkeeper_daemon_mac.keep_awake import PMSET
from hostkeeper_daemon_mac.mac import CODESIGN
from hostkeeper_daemon_mac.remote_login_probe import (
    ACCESS_SSH_GROUP,
    BANNER_DEADLINE_MS,
    BANNER_MAX,
    DAEMON_ERR_LOG,
    DSCL,
    FULL_DISK_ACCESS_QUERY,
    INSTALLED_BINARY,
    LOG_DEADLINE_MS,
    LOG_TEXT,
    PROBE_BUDGET,
    Places,
    SQLITE3,
    SSHD_CONFIG,
    SSHD_PLIST,
    SSHD_SERVICE,
    STEP_DEADLINE_MS,
    STEP_TEXT,
    SYSTEMSETUP,
    TCC_DB,
    cut,
    cut_tail,
    cut_to,
    host_tools,
    is_sleep_wake,
    newest,
    shrink_first,
    sleep_wake_events,
    wants_log_line,
    within_budget,
)

comptime STARTED: UInt64 = 1_700_000_000


def _lines(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line)
    return out^


# Proves the cut of a text: exactly the limit is kept whole and not marked, one byte more is cut to the limit and marked, and a
# two-byte character that straddles the limit is dropped whole, so the result is one byte short of the limit and valid text.
# Catches a cut in the middle of a character, and a mark on a text that fit.
def test_a_text_is_cut_at_the_limit_on_a_character_boundary() raises:
    var exact = String("a") * STEP_TEXT
    var one = cut(exact)
    assert_equal(one[0], exact)
    assert_false(one[1])
    var over = cut(exact + "b")
    assert_equal(over[0], exact)
    assert_true(over[1])
    var straddle = String("a") * (STEP_TEXT - 1) + "\u00e9"
    var cut_straddle = cut(straddle)
    assert_equal(cut_straddle[0], String("a") * (STEP_TEXT - 1))
    assert_true(cut_straddle[1])
    assert_equal(cut_to("\u00e9a", 1)[0], "")


# Proves the newest lines that fit are kept, oldest first, each with its blanks made one space, and a cut is said. Catches the
# oldest lines kept instead of the newest, the bound passed, the lines' order turned round, and a cut not said.
def test_the_newest_lines_that_fit_are_kept_in_order() raises:
    var lines = _lines("one  1", "two\t2", "three 3")
    var all = newest(lines, 100)
    assert_equal(all[0], "one 1\ntwo 2\nthree 3")
    assert_false(all[1])
    # "two 2\n" and "three 3\n" are 14 bytes: exactly the bound.
    var two = newest(lines, 14)
    assert_equal(two[0], "two 2\nthree 3")
    assert_true(two[1])
    var one = newest(lines, 13)
    assert_equal(one[0], "three 3")
    assert_true(one[1])
    var none = newest(lines, 3)
    assert_equal(none[0], "")
    assert_true(none[1])
    var empty = newest(List[String](), 3)
    assert_equal(empty[0], "")
    assert_false(empty[1])


# Proves a tail is cut from its start on a character boundary, and a head from its end. Catches a log cut from its start (losing its
# newest lines) or in a character.
def test_a_tail_is_cut_from_its_start_on_a_character_boundary() raises:
    var whole = cut_tail("abcdef", 6)
    assert_equal(whole[0], "abcdef")
    assert_false(whole[1])
    var four = cut_tail("abcdef", 4)
    assert_equal(four[0], "cdef")
    assert_true(four[1])
    var past = cut_tail("a\u00e9bc", 3)
    assert_equal(past[0], "bc")
    assert_true(past[1])
    var head = cut_to("a\u00e9bc", 2)
    assert_equal(head[0], "a")
    assert_true(head[1])


# Proves only the sleep, wake and dark wake events of the power log are read: the word after the line's time decides, a header, an
# other domain, a longer word, a bare time, a date without its blank and a time without its blank are not events, and a line whose
# 26th byte is inside a character is judged without a crash. Catches a line of another domain kept, and a crash on a line of text
# that is not ASCII.
def test_only_sleep_and_wake_events_of_the_power_log_are_kept() raises:
    var kept = _lines(
        "2026-11-16 04:57:12 -0800 Sleep               \tEntering Sleep state",
        "2026-11-16 05:13:40 -0800 DarkWake            \tDarkWake from Deep Idle",
        "2026-11-16 07:02:10 +0100 Wake                \tWake from Deep Idle",
    )
    for line in kept:
        assert_true(is_sleep_wake(line), line)
    var left = _lines(
        "Time stamp                Domain               Message",
        "2026-11-16 05:14:01 -0800 Assertions          \tPID 1 Created",
        "2026-11-16 05:14:01 -0800 Sleeping            \tnot an event",
        "2026-11-16 05:14:01 -0800 ",
        "2026-11-16T05:14:01 -0800 Sleep               \tno blank after the date",
        "2026-11-16 05:14:01X-0800 Sleep               \tno blank after the time",
        "Sleep Entering Sleep state",
        "",
        "2026-11-16 05:14:01 -0800\u00e9 Sleep",
    )
    for line in left:
        assert_false(is_sleep_wake(line), line)


# Proves a dark wake, a `Wake Requests` line and a sleep due to a maintenance sleep are not kept by the step of the power log, and
# a `Wake` whose next word is not `Requests` and a sleep of another cause are. Catches a maintenance wake taken for the end of a
# sleep, and a real wake dropped with them.
def test_a_maintenance_wake_is_not_a_line_the_power_log_step_keeps() raises:
    assert_false(wants_log_line("2026-11-16 05:13:40 -0800 DarkWake            \tDarkWake from Deep Idle [CDN]"))
    assert_false(wants_log_line("2026-11-16 05:13:41 -0800 Wake Requests       \t[process=powerd]"))
    assert_false(wants_log_line("2026-11-16 05:13:42 -0800 Sleep               \tEntering Sleep state due to 'Maintenance Sleep'"))
    assert_true(wants_log_line("2026-11-16 05:13:43 -0800 Wake                \tWake from Deep Idle [CDNVA]"))
    assert_true(wants_log_line("2026-11-16 05:13:44 -0800 Wake Reason          \tx"))
    assert_true(wants_log_line("2026-11-16 05:13:45 -0800 Sleep               \tEntering Sleep state due to 'Idle Sleep'"))
    assert_false(wants_log_line("2026-11-16 05:13:46 -0800 Assertions          \tPID 1 Created"))


def _probe_of(names: List[String], lengths: List[Int]) -> RemoteLoginProbe:
    """A probe of steps of `names`, each with that many bytes of standard output."""
    var probe = RemoteLoginProbe(STARTED)
    for i in range(len(names)):
        var made = ProbeStep(names[i])
        made.stdout = String("x") * lengths[i]
        probe.steps.append(made^)
    return probe^


def _json_len(probe: RemoteLoginProbe) -> Int:
    return probe.to_json().byte_length()


# Proves a probe over its budget loses its log first and keeps its newest lines, a probe within its budget is touched not at all,
# and one over by more than the first steps hold has each emptied in turn while the others are left whole. Catches a probe over
# its budget sent whole (and so dropped from every heartbeat), the wrong step cut first, a log cut at its newest end, and a probe
# within its budget touched at all.
def test_a_probe_over_its_budget_loses_its_log_first_and_keeps_its_newest_lines() raises:
    var small = _probe_of(_lines("power_log_sleep_wake", "sshd_print_after"), [100, 100])
    assert_true(within_budget(small.copy()) == small)

    # Over by less than the power log holds: only the power log is cut, from its start.
    var over = _probe_of(
        _lines(
            "remote_login_get_before", "power_log_sleep_wake", "sshd_print_after", "codesign_running", "power_assertions"
        ),
        [4000, 3000, 1000, 1000, 2000],
    )
    over.steps[1].stdout = String("o") * 2994 + "NEWEST"
    var fitted = within_budget(over.copy())
    assert_true(_json_len(fitted) <= PROBE_BUDGET)
    var log = fitted.steps[1].copy()
    assert_true(log.truncated)
    assert_true(log.stdout.endswith("NEWEST"))
    assert_true(log.stdout.byte_length() < 3000)
    for at in [0, 2, 3, 4]:
        assert_true(fitted.steps[at] == over.steps[at])

    # Over by more than every step of `shrink_first` holds: each of them is emptied in turn, the others are left whole.
    var big = _probe_of(_lines("remote_login_get_before", "power_assertions"), [12_000, 500])
    var cut_big = within_budget(big.copy())
    assert_true(cut_big.steps[0] == big.steps[0])
    assert_equal(cut_big.steps[1].stdout, "")
    assert_true(cut_big.steps[1].truncated)
    assert_equal(shrink_first()[0], "power_log_sleep_wake")
    assert_equal(len(shrink_first()), 6)


# Proves a step that is not a log is cut from its start (the first bytes are kept) when the probe is over its budget and no log
# step is there. Catches the head of a program's output dropped, which is what a heartbeat's reader looks at first.
def test_a_step_that_is_not_a_log_keeps_its_first_bytes() raises:
    var probe = _probe_of(_lines("sshd_print_after"), [11_000])
    probe.steps[0].stdout = String("FIRST") + String("y") * 10_995
    var fitted = within_budget(probe^)
    assert_true(fitted.steps[0].stdout.startswith("FIRST"))
    assert_true(fitted.steps[0].truncated)
    assert_true(_json_len(fitted) <= PROBE_BUDGET)


# Proves the constants are the documented ones, and the host's places and programs are the Mac's own. Catches a changed deadline, a
# tool path or a log path.
def test_the_hosts_places_and_programs_are_the_documented_ones() raises:
    assert_equal(SYSTEMSETUP, "/usr/sbin/systemsetup")
    assert_equal(DSCL, "/usr/bin/dscl")
    assert_equal(SQLITE3, "/usr/bin/sqlite3")
    assert_equal(SSHD_SERVICE, "system/com.openssh.sshd")
    assert_equal(SSHD_PLIST, "/System/Library/LaunchDaemons/ssh.plist")
    assert_equal(ACCESS_SSH_GROUP, "/Groups/com.apple.access_ssh")
    assert_equal(INSTALLED_BINARY, "/usr/local/bin/hostkeeper")
    assert_equal(
        FULL_DISK_ACCESS_QUERY,
        "SELECT client, client_type, auth_value, auth_reason FROM access WHERE service = 'kTCCServiceSystemPolicyAllFiles'",
    )
    assert_equal(STEP_DEADLINE_MS, 20_000)
    assert_equal(BANNER_DEADLINE_MS, 5_000)
    assert_equal(LOG_DEADLINE_MS, 60_000)
    assert_equal(BANNER_MAX, 255)
    assert_equal(STEP_TEXT, 1024)
    assert_equal(LOG_TEXT, 3072)
    assert_equal(PROBE_BUDGET, 10 * 1024)
    var events = sleep_wake_events()
    assert_equal(" ".join(events), "Sleep Wake DarkWake")
    var places = Places.host("/usr/local/bin/running")
    assert_equal(places.ssh_port, 22)
    assert_equal(places.banner_deadline_ms, 5_000)
    assert_equal(places.sshd_config, SSHD_CONFIG)
    assert_equal(places.tcc_db, TCC_DB)
    assert_equal(places.running, "/usr/local/bin/running")
    assert_equal(places.installed, INSTALLED_BINARY)
    assert_equal(places.daemon_log, DAEMON_ERR_LOG)
    assert_equal(DAEMON_ERR_LOG, "/var/log/hostkeeper/daemon.err.log")
    assert_equal(TCC_DB, "/Library/Application Support/com.apple.TCC/TCC.db")
    assert_true(places == Places.host("/usr/local/bin/running"))
    assert_true(places != Places.host(""))
    var tools = host_tools()
    assert_equal(tools.systemsetup.program(), SYSTEMSETUP)
    assert_equal(tools.launchctl.program(), LAUNCHCTL)
    assert_equal(tools.dscl.program(), DSCL)
    assert_equal(tools.sqlite3.program(), SQLITE3)
    assert_equal(tools.codesign.program(), CODESIGN)
    assert_equal(tools.pmset.program(), PMSET)
    assert_equal(tools.pmset_log.program(), PMSET)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
