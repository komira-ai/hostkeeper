# =============================================================================
# test_full_disk_access.mojo -- the state a listing of the TCC directory comes to, when the check is made again, what is logged,
# and the real listing over scratch directories. The clock moves only when a test moves it.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/full_disk_access_tests.rs. A host that is not a Mac is `mac = False`; the Rust test of
# the host's source on Linux is the daemon's (`mac_start`). The real listing's refusal by the system is not tested over a real
# directory (root lists a directory of mode 0), as in the Rust.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_mac.full_disk_access import (
    FullDiskAccess,
    HostFullDiskAccess,
    HostTccDirectory,
    RECHECK_SECS,
    TCC_DIR,
)
from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_daemon_mac.testing import FakeTcc, FakeUnixClock, joined
from hostkeeper_steps._sys import IoError, join, mkdir, write_atomic
from hostkeeper_steps.fakes import scratch

comptime START: UInt64 = 1_800_000_000

comptime _Source = HostFullDiskAccess[FakeTcc, FakeUnixClock, KeptSay]


struct _Rig(Movable):
    var tcc: FakeTcc
    var clock: FakeUnixClock
    var log: KeptSay

    def __init__(out self):
        self.tcc = FakeTcc()
        self.clock = FakeUnixClock(START)
        self.log = KeptSay()

    def source(self, mac: Bool) -> _Source:
        return _Source(mac, self.tcc.copy(), self.clock.copy(), self.log.copy())


def _denied() -> IoError:
    return IoError.own(IoError.PERMISSION_DENIED, "listing refused")


# Proves a Mac whose directory lists is granted from its start, and the start logs one line saying so. Catches a grant read as
# missing at the start, and a start that logs nothing or twice.
def test_a_mac_that_can_list_the_directory_starts_granted_and_logs_one_line() raises:
    var rig = _Rig()
    var source = rig.source(True)
    assert_equal(source.full_disk_access(), FullDiskAccess.GRANTED)
    assert_equal(joined(rig.log.lines()), "full disk access: granted\n")
    assert_equal(rig.tcc.calls(), 1)


# Proves a listing the system refuses with permission denied is not granted, and the refusal is not logged as a failure. Catches a
# refusal for want of permission read as an undetermined state, or as granted.
def test_a_refused_listing_is_not_granted() raises:
    var rig = _Rig()
    rig.tcc.fail_with(_denied())
    var source = rig.source(True)
    assert_equal(source.full_disk_access(), FullDiskAccess.NOT_GRANTED)
    assert_equal(joined(rig.log.lines()), "full disk access: not_granted\n")


# Proves any other error is undetermined, and its text is logged before the start line. Catches a missing directory or an
# unexpected error read as not granted, and a failure the operator cannot see in the log.
def test_any_other_error_is_undetermined_and_logged() raises:
    var rig = _Rig()
    rig.tcc.fail_with(IoError.own(IoError.NOT_FOUND, "listing refused"))
    var source = rig.source(True)
    assert_equal(source.full_disk_access(), FullDiskAccess.UNDETERMINED)
    assert_equal(
        joined(rig.log.lines()),
        "full disk access: the check failed: listing refused\nfull disk access: undetermined\n",
    )


# Proves a host that is not a Mac answers not applicable, never lists the directory, and logs nothing, however much time passes.
# Catches a Linux host that lists a Mac's directory, or one reported as not granted.
def test_a_host_that_is_not_a_mac_is_not_applicable_and_never_lists() raises:
    var rig = _Rig()
    rig.tcc.fail_with(_denied())
    var source = rig.source(False)
    assert_equal(source.full_disk_access(), FullDiskAccess.NOT_APPLICABLE)
    rig.clock.advance(10 * RECHECK_SECS)
    assert_equal(source.full_disk_access(), FullDiskAccess.NOT_APPLICABLE)
    assert_equal(rig.tcc.calls(), 0)
    assert_equal(len(rig.log.lines()), 0)


# Proves a heartbeat that reads the state less than 60 seconds after the last check gets that check's state without listing
# again. Catches a check at every heartbeat (a listing every 15 seconds), and a change shown before the minute is up.
def test_the_state_stands_until_the_recheck_period_has_passed() raises:
    var rig = _Rig()
    var source = rig.source(True)
    rig.tcc.fail_with(_denied())
    rig.clock.advance(RECHECK_SECS - 1)
    assert_equal(source.full_disk_access(), FullDiskAccess.GRANTED)
    assert_equal(source.full_disk_access(), FullDiskAccess.GRANTED)
    assert_equal(rig.tcc.calls(), 1)
    assert_equal(joined(rig.log.lines()), "full disk access: granted\n")


# Proves once 60 seconds have passed a heartbeat that reads the state checks again, a state that changed is reported and logged as
# "from -> to", and the check made then stands for a minute. Catches a profile installed or removed that never shows, and a change
# that is not logged.
def test_a_change_shows_at_the_next_read_after_the_period_and_is_logged() raises:
    var rig = _Rig()
    var source = rig.source(True)
    rig.tcc.fail_with(_denied())
    rig.clock.advance(RECHECK_SECS)
    assert_equal(source.full_disk_access(), FullDiskAccess.NOT_GRANTED)
    assert_equal(rig.tcc.calls(), 2)
    rig.tcc.work()
    rig.clock.advance(RECHECK_SECS - 1)
    assert_equal(source.full_disk_access(), FullDiskAccess.NOT_GRANTED)
    assert_equal(rig.tcc.calls(), 2)
    rig.clock.advance(1)
    assert_equal(source.full_disk_access(), FullDiskAccess.GRANTED)
    assert_equal(
        joined(rig.log.lines()),
        "full disk access: granted\nfull disk access: granted -> not_granted\nfull disk access: not_granted -> granted\n",
    )


# Proves a check that finds the state it found before logs nothing. Catches a log line at every check.
def test_a_check_that_finds_the_same_state_logs_nothing() raises:
    var rig = _Rig()
    var source = rig.source(True)
    for _ in range(3):
        rig.clock.advance(RECHECK_SECS)
        assert_equal(source.full_disk_access(), FullDiskAccess.GRANTED)
    assert_equal(rig.tcc.calls(), 4)
    assert_equal(joined(rig.log.lines()), "full disk access: granted\n")


# Proves a unix clock that is set back by the period or more also makes the next read check again. Catches a state that stays stale
# for as long as the clock was set back.
def test_a_clock_set_back_makes_the_next_read_check_again() raises:
    var rig = _Rig()
    var source = rig.source(True)
    rig.tcc.fail_with(_denied())
    rig.clock.set_unix(START - RECHECK_SECS)
    assert_equal(source.full_disk_access(), FullDiskAccess.NOT_GRANTED)
    assert_equal(rig.tcc.calls(), 2)


# Proves the real listing is ok for an empty directory and for one holding an entry, and fails with the system's error for a
# directory that is not there and for a file. Catches a listing that needs an entry to be present, and an error swallowed.
def test_the_real_listing_reads_a_directory_and_fails_for_anything_else() raises:
    var dir = scratch(test_tmpdir(), "fda_list")
    var tcc = join(dir, "tcc")
    mkdir(tcc)
    HostTccDirectory(tcc).list()
    write_atomic(tcc, "entry", String("x").as_bytes())
    HostTccDirectory(tcc).list()
    var missing = String()
    try:
        HostTccDirectory(join(dir, "absent")).list()
    except e:
        assert_equal(e.kind, IoError.NOT_FOUND)
        missing = String(e)
    assert_equal(missing, "No such file or directory (os error 2)")
    var failed = False
    try:
        HostTccDirectory(join(tcc, "entry")).list()
    except e:
        failed = True
    assert_true(failed)


# Proves over real directories the source reads what the system says: a directory it may list is granted, and a directory that
# is not there is undetermined. Catches a listing that succeeds read as anything but granted, and a missing directory read as not
# granted.
def test_over_real_directories_the_source_maps_the_systems_answer() raises:
    var dir = scratch(test_tmpdir(), "fda_real")
    var open = join(dir, "open")
    mkdir(open)
    write_atomic(open, "entry", List[UInt8]())
    var log = KeptSay()
    var granted = HostFullDiskAccess[HostTccDirectory, FakeUnixClock, KeptSay](
        True, HostTccDirectory(open), FakeUnixClock(START), log.copy()
    )
    assert_equal(granted.full_disk_access(), FullDiskAccess.GRANTED)
    var absent = HostFullDiskAccess[HostTccDirectory, FakeUnixClock, KeptSay](
        True, HostTccDirectory(join(dir, "absent")), FakeUnixClock(START), log.copy()
    )
    assert_equal(absent.full_disk_access(), FullDiskAccess.UNDETERMINED)


# Proves the host's directory is the one the design names, and the state words are those of the heartbeat. Catches the directory
# changed to a path that is not the one only the grant allows.
def test_the_hosts_directory_is_the_tcc_directory() raises:
    assert_equal(TCC_DIR, "/Library/Application Support/com.apple.TCC")
    assert_equal(HostTccDirectory.host().path, "/Library/Application Support/com.apple.TCC")
    assert_equal(RECHECK_SECS, 60)
    assert_equal(String(FullDiskAccess.GRANTED), "granted")
    assert_equal(String(FullDiskAccess.NOT_GRANTED), "not_granted")
    assert_equal(String(FullDiskAccess.NOT_APPLICABLE), "not_applicable")
    assert_equal(String(FullDiskAccess.UNDETERMINED), "undetermined")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
