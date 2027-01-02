# =============================================================================
# test_start_line.mojo -- the lane sizes on the start line.
# =============================================================================
#
# The design's first test of step H14 (docs/design/mojo-hostkeeper.md, section 3.2 and the H14 row of 6.2): the line `serve` prints once its listeners
# are bound names where each listener is and, after the addresses, the size of each lane, each taken from its one source: `--database-pool`, the
# console and tunnel limits, one accept thread per listener, and the worker count the process is given.
#
# The port of the start-line tests of crates/hostkeeper-coordinator/tests/:
#
#   lan_listen.rs    the_start_line_names_the_lan_listener_after_the_other_two  -> test_the_start_line_names_the_lan_listener_after_the_other_two
#   health_listen.rs the start line with `health=`, with and without `lan=`     -> test_the_start_line_names_the_health_listener_last_with_and_without_lan
#   health_listen.rs there_is_no_health_listener_without_the_flag (the line)    -> test_there_is_no_health_word_without_the_flag
#
# with the lane words appended to each expected line.
#
# Differences from the Rust, stated:
#
# - The Rust tests read the line from a started coordinator over a fake network; these give `start_line` a `Bound` and the lanes, as the line is a
#   pure function of them. That the program prints the line once after binding, and the lane sizes it prints, is test_start's.
# - The version is given to `start_line` (the Rust reads `CARGO_PKG_VERSION`); the tests give `0.1.0`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator.flags import ServeFlags, serve_flags
from hostkeeper_coordinator.lanes import Bound, FILE_LANE, INSTANCE_LANE, JOBS_LANE, Lanes, start_line

comptime _VERSION = "0.1.0"


def _lanes() -> Lanes:
    """Lanes of distinct sizes, so each word of the line can only come from its own field."""
    return Lanes(workers=6, accept=3, streams=24, store=5)


def _bound(lan: Optional[String], health: Optional[String]) -> Bound:
    return Bound("192.0.2.1:1", "192.0.2.1:2", lan, health)


# Catches: a start line that leaves out where the LAN listener is (the end-to-end test of network install reads the address from it), one that names
# it where there is none, or one that puts it before `control=`.
def test_the_start_line_names_the_lan_listener_after_the_other_two() raises:
    """Proves: the line is the version, `heartbeat=`, `control=`, then `lan=` with the LAN listener bound, then the lane words; without the LAN
    listener it has no `lan=`."""
    var lanes = _lanes()
    assert_equal(
        start_line(_VERSION, _bound(Optional[String]("192.0.2.7:3"), Optional[String]()), lanes),
        "hostkeeper-coordinator 0.1.0 heartbeat=192.0.2.1:1 control=192.0.2.1:2 lan=192.0.2.7:3"
        + " workers=6 accept=3 streams=24 store=5 instance=1 jobs=1 file=1",
    )
    assert_equal(
        start_line(_VERSION, _bound(Optional[String](), Optional[String]()), lanes),
        "hostkeeper-coordinator 0.1.0 heartbeat=192.0.2.1:1 control=192.0.2.1:2"
        + " workers=6 accept=3 streams=24 store=5 instance=1 jobs=1 file=1",
    )


# Catches: a health listener named before the LAN listener, or in the middle of the lane words; the words the gates read by key must be found after it.
def test_the_start_line_names_the_health_listener_last_with_and_without_lan() raises:
    """Proves: with `--health-listen` the line has `health=` after `control=` (and after `lan=` when there is one), and the lane words follow it."""
    var lanes = _lanes()
    assert_equal(
        start_line(_VERSION, _bound(Optional[String](), Optional[String]("127.0.0.1:9")), lanes),
        "hostkeeper-coordinator 0.1.0 heartbeat=192.0.2.1:1 control=192.0.2.1:2 health=127.0.0.1:9"
        + " workers=6 accept=3 streams=24 store=5 instance=1 jobs=1 file=1",
    )
    assert_equal(
        start_line(_VERSION, _bound(Optional[String]("192.0.2.7:3"), Optional[String]("127.0.0.1:9")), lanes),
        "hostkeeper-coordinator 0.1.0 heartbeat=192.0.2.1:1 control=192.0.2.1:2 lan=192.0.2.7:3 health=127.0.0.1:9"
        + " workers=6 accept=3 streams=24 store=5 instance=1 jobs=1 file=1",
    )


# Catches: a health listener named by default, on an address no flag named.
def test_there_is_no_health_word_without_the_flag() raises:
    """Proves: a `Bound` with no health listener gives a line with no `health=` word and no `lan=` word."""
    var line = start_line(_VERSION, _bound(Optional[String](), Optional[String]()), _lanes())
    assert_false(Bool(line.find("health=")))
    assert_false(Bool(line.find("lan=")))
    assert_true(Bool(line.find("heartbeat=192.0.2.1:1 control=192.0.2.1:2 workers=6")))


# Catches: lane words in another order than the gates and the design name them in, or a word dropped, renamed or joined with another separator.
def test_the_lane_words_are_in_the_order_of_the_design_one_space_apart() raises:
    """Proves: `Lanes.words` is `workers=<w> accept=<a> streams=<s> store=<n> instance=1 jobs=1 file=1` exactly, each number from its own field."""
    assert_equal(_lanes().words(), "workers=6 accept=3 streams=24 store=5 instance=1 jobs=1 file=1")
    assert_equal(Lanes(1, 2, 3, 4).words(), "workers=1 accept=2 streams=3 store=4 instance=1 jobs=1 file=1")


# Catches: a lane of the program that is not one thread, as the design's table has it.
def test_the_instance_jobs_and_file_lanes_are_one_thread_each() raises:
    """Proves: the instance beat, the jobs and the reload lanes are 1 each, in the constants and in the lanes a start makes."""
    assert_equal(INSTANCE_LANE, 1)
    assert_equal(JOBS_LANE, 1)
    assert_equal(FILE_LANE, 1)
    var lanes = Lanes.of_sizes(4, 8, 16, False, False, False, 2)
    assert_equal(lanes.instance, 1)
    assert_equal(lanes.jobs, 1)
    assert_equal(lanes.file, 1)


# Catches: a store lane that is not `--database-pool`, or a worker count that is recomputed instead of the one the process was given.
def test_the_store_lane_is_the_database_pool_and_the_workers_are_the_count_given() raises:
    """Proves: `store` is `--database-pool` and `workers` is the count given, whatever the other sizes are."""
    var lanes = Lanes.of_sizes(7, 8, 16, False, False, False, 3)
    assert_equal(lanes.store, 7)
    assert_equal(lanes.workers, 3)
    lanes = Lanes.of_sizes(1, 256, 1024, True, True, True, 64)
    assert_equal(lanes.store, 1)
    assert_equal(lanes.workers, 64)


# Catches: tunnels counted as streams with no SSH CA (they are not served then), or left out of the streams when they are.
def test_the_streams_lane_is_the_console_sessions_plus_the_tunnels_only_with_the_ssh_ca() raises:
    """Proves: `streams` is `--console-max-sessions` without `--ssh-ca-secret-file` (`--ssh-max-tunnels` ignored), and the sum of both with it."""
    assert_equal(Lanes.of_sizes(4, 8, 16, False, False, False, 2).streams, 8)
    assert_equal(Lanes.of_sizes(4, 8, 16, True, False, False, 2).streams, 24)
    assert_equal(Lanes.of_sizes(4, 256, 1024, True, False, False, 2).streams, 1280)
    assert_equal(Lanes.of_sizes(4, 1, 1, True, False, False, 2).streams, 2)


# Catches: an accept lane that does not count a listener, so a listener has no thread to accept on, or counts one that is not bound.
def test_one_accept_thread_per_listener() raises:
    """Proves: `accept` is 2 (heartbeat and private), 3 with `--lan-listen`, 3 with `--health-listen`, 4 with both."""
    assert_equal(Lanes.of_sizes(4, 8, 16, False, False, False, 2).accept, 2)
    assert_equal(Lanes.of_sizes(4, 8, 16, False, True, False, 2).accept, 3)
    assert_equal(Lanes.of_sizes(4, 8, 16, False, False, True, 2).accept, 3)
    assert_equal(Lanes.of_sizes(4, 8, 16, False, True, True, 2).accept, 4)


# Catches: a field compared wrongly, so two starts of different sizes read as the same.
def test_lanes_and_bound_compare_by_every_field() raises:
    """Proves: equal values are equal and a difference in any one field makes them unequal."""
    assert_true(_lanes() == Lanes(6, 3, 24, 5))
    assert_false(_lanes() == Lanes(7, 3, 24, 5))
    assert_false(_lanes() == Lanes(6, 4, 24, 5))
    assert_false(_lanes() == Lanes(6, 3, 25, 5))
    assert_false(_lanes() == Lanes(6, 3, 24, 6))
    assert_false(_lanes() == Lanes(6, 3, 24, 5, 2))
    assert_false(_lanes() == Lanes(6, 3, 24, 5, 1, 2))
    assert_false(_lanes() == Lanes(6, 3, 24, 5, 1, 1, 2))
    var bound = _bound(Optional[String]("192.0.2.7:3"), Optional[String]("127.0.0.1:9"))
    assert_true(bound == _bound(Optional[String]("192.0.2.7:3"), Optional[String]("127.0.0.1:9")))
    assert_false(bound == _bound(Optional[String](), Optional[String]("127.0.0.1:9")))
    assert_false(bound == _bound(Optional[String]("192.0.2.7:3"), Optional[String]()))
    assert_false(bound == _bound(Optional[String]("192.0.2.8:3"), Optional[String]("127.0.0.1:9")))
    assert_false(bound == Bound("192.0.2.1:9", "192.0.2.1:2", bound.lan, bound.health))
    assert_false(bound == Bound("192.0.2.1:1", "192.0.2.1:9", bound.lan, bound.health))


def _serve(extra: List[String]) raises -> ServeFlags:
    """The flags of `serve` with the fewest that parse, then `extra`."""
    var args = List[String]()
    args.append("--heartbeat-listen")
    args.append("127.0.0.1:0")
    args.append("--private-listen")
    args.append("127.0.0.1:0")
    args.append("--tls-cert")
    args.append("c")
    args.append("--tls-key")
    args.append("k")
    args.append("--client-ca")
    args.append("a")
    args.append("--oidc-config")
    args.append("o")
    args.append("--database-dsn-file")
    args.append("d")
    args.append("--halt-marker-file")
    args.append("h")
    for i in range(len(extra)):
        args.append(extra[i])
    return serve_flags(args)


# Catches: a lane that reads the default of a flag it should read the given value of, or a size that is no flag's (a flag added where the design says a
# constant of the release).
def test_the_lanes_of_the_flags_of_serve_follow_each_flags_default_and_given_value() raises:
    """Proves: with the fewest flags the lanes are the defaults (`--database-pool` 4, `--console-max-sessions` 8, no tunnels counted, two accept
    threads) and the given worker count; `--database-pool` and `--console-max-sessions` given move `store` and `streams` only."""
    var lanes = Lanes.of(_serve(List[String]()), 5)
    assert_true(lanes == Lanes(5, 2, 8, 4))
    assert_equal(lanes.words(), "workers=5 accept=2 streams=8 store=4 instance=1 jobs=1 file=1")
    lanes = Lanes.of(_serve(["--database-pool", "9", "--console-max-sessions", "11"]), 5)
    assert_true(lanes == Lanes(5, 2, 11, 9))


# Catches: a tunnel limit counted without the CA that serves tunnels, or a health listener with no accept thread.
def test_the_lanes_of_the_flags_of_serve_count_the_tunnels_with_the_ssh_ca_and_each_listener() raises:
    """Proves: with `--ssh-ca-secret-file` the streams are `--console-max-sessions` plus `--ssh-max-tunnels` (default 16); `--health-listen` is a third
    accept thread; `--lan-listen` (with the flags it needs) a further one."""
    var ssh: List[String] = ["--ssh-ca-secret-file", "s", "--ssh-operators-file", "o"]
    var lanes = Lanes.of(_serve(ssh), 2)
    assert_equal(lanes.streams, 24)
    ssh.append("--ssh-max-tunnels")
    ssh.append("5")
    ssh.append("--console-max-sessions")
    ssh.append("3")
    lanes = Lanes.of(_serve(ssh), 2)
    assert_equal(lanes.streams, 8)
    assert_equal(lanes.accept, 2)

    lanes = Lanes.of(_serve(["--health-listen", "127.0.0.1:9"]), 2)
    assert_equal(lanes.accept, 3)

    var lan: List[String] = [
        "--lan-listen",
        "192.0.2.7:3",
        "--ca-key-file",
        "ca.key",
        "--server-cert-file",
        "server.pem",
        "--server-name",
        "coordinator.example.com",
    ]
    lanes = Lanes.of(_serve(lan), 2)
    assert_equal(lanes.accept, 3)
    lan.append("--health-listen")
    lan.append("127.0.0.1:9")
    lanes = Lanes.of(_serve(lan), 2)
    assert_equal(lanes.accept, 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
