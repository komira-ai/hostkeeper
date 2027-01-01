# =============================================================================
# test_ssh_book.mojo -- the book of the SSH tunnels: the memory book through the suite both books pass, and the pure parts of the book.
# =============================================================================
#
# Proves that ssh_book.mojo, ssh_book_memory.mojo and ssh_book_any.mojo keep what crates/hostkeeper-coordinator/src/ssh_book_tests.rs pins.
#
# Ports, under their Rust names: the 14 shared cases (`an_open_records_the_tunnel_and_its_line`,
# `an_open_is_refused_for_the_first_defect_in_the_documented_order`,
# `the_limits_are_one_tunnel_per_operator_per_host_and_a_count_per_operator`, `a_close_removes_the_tunnel_and_writes_its_line_once`,
# `a_poll_reports_the_revoked_and_the_gone_and_refreshes_its_own`, `a_poll_reaps_the_stale_tunnels_of_other_instances`,
# `a_poll_reaps_its_own_stale_row_that_it_does_not_hold_and_keeps_the_ones_it_does`, `a_heartbeat_from_another_address_writes_one_line`,
# `a_changed_host_key_writes_one_line_per_change_and_only_with_a_pin`,
# `an_empty_report_keeps_the_reported_set_and_two_changes_write_two_lines`,
# `a_pin_is_taken_only_for_the_reported_set_and_replaces_an_earlier_one`, `a_refused_audit_write_changes_nothing`,
# `an_unknown_host_has_no_keys`, `the_last_heartbeat_time_never_goes_back`), each on the memory book directly and behind `AnyBook`;
# then `each_cause_has_its_token`, `the_details_are_exact_json`, `same_set_ignores_order_and_repeats`,
# `the_state_of_the_host_keys_is_no_pin_pinned_or_changed` and `the_memory_helpers_ignore_what_is_not_there`.
# The same cases run on Postgres in test_pg_ssh_book.
# Differences from the Rust: the audit lines are read as `by|action|subject|detail` texts, a refusal as its kind; `close_detail` takes the
# byte counts as two numbers and a flag that says whether they are counted, where the Rust takes an option of a pair.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_ssh.ssh_book import (
    Cause,
    HostKeys,
    OpenRefused,
    PinRefused,
    address_detail,
    close_detail,
    keys_detail,
    open_detail,
    same_set,
)
from hostkeeper_coordinator_ssh.ssh_book_any import AnyBook
from hostkeeper_coordinator_ssh.ssh_book_conformance import (
    BookWorld,
    _keys,
    case_a_changed_host_key_writes_one_line_per_change_and_only_with_a_pin,
    case_a_close_removes_the_tunnel_and_writes_its_line_once,
    case_a_heartbeat_from_another_address_writes_one_line,
    case_a_pin_is_taken_only_for_the_reported_set_and_replaces_an_earlier_one,
    case_a_poll_reaps_its_own_stale_row_that_it_does_not_hold_and_keeps_the_ones_it_does,
    case_a_poll_reaps_the_stale_tunnels_of_other_instances,
    case_a_poll_reports_the_revoked_and_the_gone_and_refreshes_its_own,
    case_a_refused_audit_write_changes_nothing,
    case_an_empty_report_keeps_the_reported_set_and_two_changes_write_two_lines,
    case_an_open_is_refused_for_the_first_defect_in_the_documented_order,
    case_an_open_records_the_tunnel_and_its_line,
    case_an_unknown_host_has_no_keys,
    case_the_last_heartbeat_time_never_goes_back,
    case_the_limits_are_one_tunnel_per_operator_per_host_and_a_count_per_operator,
)
from hostkeeper_coordinator_ssh.ssh_book_memory import MemoryBook
from hostkeeper_coordinator_ssh.ssh_ledger import Issue, Revocation
from hostkeeper_coordinator_ssh.ssh_ledger_memory import MemoryLedger


struct MemoryWorld(BookWorld, Copyable, Movable):
    """The memory book over a memory ledger at a fixed time, directly or behind `AnyBook`."""

    var ledger: MemoryLedger
    var memory: MemoryBook
    var through_any: Bool

    def __init__(out self, through_any: Bool):
        self.ledger = MemoryLedger(1_800_000_000)
        self.memory = MemoryBook.over(self.ledger)
        self.through_any = through_any

    def book(self) -> AnyBook:
        return AnyBook(self.memory.copy())

    def issue(self, operator: String, host: String, ttl_secs: UInt64) raises -> UInt64:
        return self.ledger.issue(Issue(operator.copy(), Optional[String](), host.copy(), "SHA256:abc", ttl_secs, "")).serial

    def revoke(self, serial: UInt64) raises:
        _ = self.ledger.revoke("carol", Revocation.of_serial(serial))

    def lines(self) raises -> List[String]:
        var out = List[String]()
        var rows = self.ledger.audit()
        for i in range(len(rows)):
            out.append(rows[i].line.by + "|" + rows[i].line.action + "|" + rows[i].line.subject.or_else("") + "|" + rows[i].line.detail)
        return out^

    def tunnel_ids(self) raises -> List[UInt64]:
        return self.memory.tunnel_ids()

    def seen(self, host: String) raises -> Optional[UInt64]:
        return self.memory.seen(host)

    def shift_host(self, host: String, secs: UInt64, back: Bool) raises:
        self.memory.shift_host(host, secs, back)

    def age_tunnel(self, id: UInt64, secs: UInt64) raises:
        self.memory.age_tunnel(id, secs)

    def break_audit(self) raises:
        self.ledger.refuse_next(1_000_000)

    def fix_audit(self) raises:
        self.ledger.refuse_next(0)


# Proves: each case of the shared suite passes on the memory book, directly and behind `AnyBook`.
# Catches: a rule the Rust memory book keeps and this one does not, in the words of the Rust test that states it.
def test_the_memory_book_passes_the_shared_suite() raises:
    for through in range(2):
        var any = through == 1
        case_an_open_records_the_tunnel_and_its_line(MemoryWorld(any))
        case_an_open_is_refused_for_the_first_defect_in_the_documented_order(MemoryWorld(any))
        case_the_limits_are_one_tunnel_per_operator_per_host_and_a_count_per_operator(MemoryWorld(any))
        case_a_close_removes_the_tunnel_and_writes_its_line_once(MemoryWorld(any))
        case_a_poll_reports_the_revoked_and_the_gone_and_refreshes_its_own(MemoryWorld(any))
        case_a_poll_reaps_the_stale_tunnels_of_other_instances(MemoryWorld(any))
        case_a_poll_reaps_its_own_stale_row_that_it_does_not_hold_and_keeps_the_ones_it_does(MemoryWorld(any))
        case_a_heartbeat_from_another_address_writes_one_line(MemoryWorld(any))
        case_a_changed_host_key_writes_one_line_per_change_and_only_with_a_pin(MemoryWorld(any))
        case_an_empty_report_keeps_the_reported_set_and_two_changes_write_two_lines(MemoryWorld(any))
        case_a_pin_is_taken_only_for_the_reported_set_and_replaces_an_earlier_one(MemoryWorld(any))
        case_a_refused_audit_write_changes_nothing(MemoryWorld(any))
        case_an_unknown_host_has_no_keys(MemoryWorld(any))
        case_the_last_heartbeat_time_never_goes_back(MemoryWorld(any))


# Catches: a cause spelled other than the words a client and the audit hold.
def test_each_cause_has_its_token() raises:
    """Proves: each of the ten causes has its token."""
    var tokens = _keys("eof", "idle", "max_session", "token_revoked", "revoked", "not_permitted", "host_closed", "coordinator_stopping", "instance_lost", "error")
    for i in range(10):
        assert_equal(Cause(i).as_str(), tokens[i])


# Catches: a detail whose text differs from the Rust's by a byte (the audit chain hashes it).
def test_the_details_are_exact_json() raises:
    """Proves: the five details are the Rust's exact texts, a cause of `instance_lost` carries no byte counts, and a quote is escaped."""
    assert_equal(open_detail(7, 42, "192.0.2.7", "0123456789abcdef"), '{"tunnel":7,"serial":42,"address":"192.0.2.7","instance":"0123456789abcdef"}')
    assert_equal(close_detail(7, Cause.MAX_SESSION, True, 1, 2, 3), '{"tunnel":7,"cause":"max_session","bytes_up":1,"bytes_down":2,"seconds_open":3}')
    assert_equal(close_detail(7, Cause.INSTANCE_LOST, False, 0, 0, 3), '{"tunnel":7,"cause":"instance_lost","seconds_open":3}')
    assert_equal(address_detail("192.0.2.7", "2001:db8::1"), '{"before":"192.0.2.7","after":"2001:db8::1"}')
    assert_equal(keys_detail(_keys('a"b'), _keys("c", "d")), '{"pinned":["a\\"b"],"reported":["c","d"]}')


# Catches: a set compared as a list, so a host reporting its keys in another order looks changed.
def test_same_set_ignores_order_and_repeats() raises:
    """Proves: the same keys in another order or with repeats are one set; a different or a missing key is not."""
    assert_true(same_set(_keys("a", "b"), _keys("b", "a")))
    assert_true(same_set(_keys("a", "a", "b"), _keys("b", "a")))
    assert_true(same_set(List[String](), List[String]()))
    assert_false(same_set(_keys("a"), _keys("a", "b")))
    assert_false(same_set(_keys("a", "b"), _keys("a", "c")))
    assert_false(same_set(_keys("a"), List[String]()))


# Catches: a state read from the wrong field.
def test_the_state_of_the_host_keys_is_no_pin_pinned_or_changed() raises:
    """Proves: no pin is `no_pin` whatever is reported; a pin equal to the report in any order, or with nothing reported, is `pinned`; another report is `changed`."""
    assert_equal(HostKeys(Optional[List[String]](), List[String]()).state(), "no_pin")
    assert_equal(HostKeys(Optional[List[String]](), _keys("a")).state(), "no_pin")
    assert_equal(HostKeys(Optional[List[String]](_keys("a", "b")), _keys("b", "a")).state(), "pinned")
    assert_equal(HostKeys(Optional[List[String]](_keys("a")), List[String]()).state(), "pinned")
    assert_equal(HostKeys(Optional[List[String]](_keys("a")), _keys("b")).state(), "changed")


# Catches: a test helper that raises or invents a row for a host or tunnel that is not there.
def test_the_memory_helpers_ignore_what_is_not_there() raises:
    """Proves: shifting a host or ageing a tunnel that is not held changes nothing, and shifting a held host forward moves its time by that much."""
    var world = MemoryWorld(False)
    world.shift_host("nobody", 5, True)
    world.age_tunnel(1, 5)
    assert_false(Bool(world.memory.address("nobody")))
    world.book().heard("node-07", "192.0.2.7", List[String]())
    var seen = world.seen("node-07").value()
    world.shift_host("node-07", 5, False)
    assert_equal(world.seen("node-07").value(), seen + 5)
    assert_equal(world.memory.address("node-07").value(), "192.0.2.7")


# Catches: a refusal whose text the audit and the logs would show as another.
def test_the_refusals_are_written_as_the_rust_writes_them() raises:
    """Proves: each kind of an open's refusal and of a pin's is written as its word, and one the book could not write carries the database's words."""
    assert_equal(String(OpenRefused(OpenRefused.BAD_SERIAL, "")), "bad_serial")
    assert_equal(String(OpenRefused(OpenRefused.NO_ADDRESS, "")), "no_address")
    assert_equal(String(OpenRefused(OpenRefused.HOST_NOT_LIVE, "")), "host_not_live")
    assert_equal(String(OpenRefused(OpenRefused.TOO_MANY, "")), "too_many_tunnels")
    assert_equal(String(OpenRefused.unwritten("table gone")), "the book could not be written: table gone")
    assert_equal(String(PinRefused.not_reported()), "not_reported")
    assert_equal(String(PinRefused.unwritten("table gone")), "the book could not be written: table gone")
    assert_true(OpenRefused.unwritten("a") != OpenRefused.unwritten("b"))
    assert_true(PinRefused.unwritten("a") != PinRefused.not_reported())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
