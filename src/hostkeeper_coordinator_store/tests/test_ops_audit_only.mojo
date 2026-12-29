# =============================================================================
# test_ops_audit_only.mojo -- the audit-only append: a numbered line that changes no operations state.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/audit_only_tests.rs (the tests of `OpsStore::append_audit_only`, ops_audit_only.rs):
# `an_audit_only_line_takes_the_next_seq_and_stays_out_of_the_status_ring`,
# `console_open_is_not_made_when_the_audit_line_cannot_be_appended`, `an_audit_only_line_lands_after_what_is_pending`,
# `every_failure_of_an_audit_only_line_is_audit_unavailable`, `a_burst_of_audit_only_lines_pushes_no_change_out_of_the_ring` and
# `the_previous_release_still_reads_every_file_this_release_writes`.
#
# Differences from the Rust tests. The Rust ones that run over files (the first, the second and the last) read the ops file and
# the audit file and make the audit path unwritable with a directory; the files backend is not ported (Decision D5), so they run
# against the fake backend: "the ops file is not rewritten" is "the committed operations state and the number of commits are
# those of the change before", "the audit file cannot take the line" is `Fake.refuse(audit_failure())`, a store "opened again on
# the files" is the `open` of `OpsStore` on a copy of the fake, and the audit file's lines are the fake's (`Fake.audit`, written with
# `AuditLine.to_json`, which is the text of a file's line). The last test keeps what has a meaning without a file: the shape of each line
# (its keys, in order, and what the release before's reader takes from it) and that the state is left as it was; the start of the release
# before on the ops file (`ops_downgrade_tests::previous::reads`) and the console's own files are the files backend's and the console's.
# One test is added that the Rust file has no counterpart of: `an_audit_only_failure_says_what_kept_the_line_out`, which holds the
# exact text of the error (the Rust asserts the variant alone).
# Not ported: nothing else of audit_only_tests.rs (the Postgres start is in store/postgres/tests/audit_only.rs).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import member, parse_document, write_text
from hostkeeper_coordinator_store.audit import AUDIT_RING, AuditEntry, AuditLine, Named
from hostkeeper_coordinator_store.audit_actions import (
    AuditOnly,
    BOOT_DEVICE_SET,
    CONSOLE_CLOSE,
    CONSOLE_COORDINATOR_START,
    CONSOLE_DENIED,
    CONSOLE_OPEN,
    POWER_ACTION,
)
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake
from hostkeeper_coordinator_store.role_limits import object_keys
from hostkeeper_coordinator_store.unix_clock import UnixClock

comptime AT: UInt64 = 1_800_000_000


def _store(fake: Fake) -> OpsStore[Fake]:
    """A store over `fake` holding nothing, its audit stamped `AT`."""
    return ops_on_fake(fake, OpsState()).with_unix(UnixClock.fixed(AT))


def _make(store: OpsStore[Fake], by: String, action: String) raises -> AuditEntry:
    """One change by `by` of `action`, written before memory, as numbered."""
    var open = store.open_change(Write.BEFORE_MEMORY)
    return store.land(open^, AuditEntry.new(by, action))


def _open_line(store: OpsStore[Fake]) raises OpsError -> AuditEntry:
    """A console open by `alice` on `node-02`."""
    return store.append_audit_only(
        AuditOnly.CONSOLE_OPEN,
        Named(String("alice")),
        Optional[String]("node-02"),
        Optional[String]("boot order; session=ab12; kind=serial"),
    )


def _seqs(entries: List[AuditEntry]) -> List[UInt64]:
    var out = List[UInt64]()
    for entry in entries:
        out.append(entry.seq)
    return out^


def _strings_of(numbers: List[UInt64]) -> List[String]:
    var out = List[String]()
    for n in numbers:
        out.append(String(n))
    return out^


def _is_audit_unavailable(store: OpsStore[Fake]) -> Bool:
    """Whether an audit-only line of the store is refused `AuditUnavailable`."""
    try:
        _ = _open_line(store)
    except why:
        return why.kind == OpsError.AUDIT_UNAVAILABLE
    return False


# Proves: an audit-only line takes the number after the newest change's, lands in the audit as a line of the shape every
# change's has (by exact equality), and leaves the ring, the state and the committed operations state as they were; the next
# change takes the number after it, and a store opened again on the backend numbers on from it with a ring that still holds
# the changes only.
# Catches: a console line that enters the `/v1/status` ring or rewrites the operations state, one that reuses a change's
# number or is numbered from the ring alone, and a restart that brings it into the ring or numbers the next line again.
def test_an_audit_only_line_takes_the_next_seq_and_stays_out_of_the_status_ring() raises:
    var fake = Fake()
    var store = _store(fake)
    var include = _make(store, "alice", "include")
    var held = fake.ops()
    var commits = fake.commits()

    var line = _open_line(store)
    assert_equal(line.seq, 2)
    assert_equal(line.action, "console_open")
    var ring = store.state().audit.copy()
    assert_equal(len(ring), 1)
    assert_true(ring[0] == include)
    assert_true(fake.ops() == held, "not rewritten")
    assert_equal(fake.commits(), commits + 1)
    assert_equal(len(fake.audit()), 2)
    assert_equal(
        write_text(fake.audit()[1].to_json()),
        '{"seq":2,"at_unix":1800000000,"by":"alice","action":"console_open","detail":'
        '{"node_id":"node-02","reason":"boot order; session=ab12; kind=serial"}}',
    )

    var exclude = _make(store, "alice", "exclude")
    assert_equal(exclude.seq, 3)
    assert_equal(String(",").join(_strings_of(_seqs(store.state().audit))), "1,3")
    assert_equal(String(",").join(_strings_of(_seqs(store.audit_log()))), "1,2,3")

    var again = OpsStore[Fake].open(fake.copy()).with_unix(UnixClock.fixed(AT))
    assert_equal(String(",").join(_strings_of(_seqs(again.state().audit))), "1,3")
    var power = again.append_audit_only(
        AuditOnly.POWER_ACTION, Named(String("alice")), Optional[String]("node-02"), Optional[String]()
    )
    assert_equal(power.seq, 4)
    assert_equal(String(",").join(_strings_of(_seqs(again.state().audit))), "1,3")


# Proves: an audit-only line that the backend cannot take is refused `AuditUnavailable` with nothing written (no committed
# state, no ring entry), and once the backend can take it the next line takes the number the refused one would have had.
# Catches: a console session opened with no `console_open` line (the caller would act on an answer that is not an error),
# and a number spent by a line that never landed.
def test_console_open_is_not_made_when_the_audit_line_cannot_be_appended() raises:
    var fake = Fake()
    var store = _store(fake)
    fake.refuse(audit_failure())
    assert_true(_is_audit_unavailable(store))
    assert_equal(len(store.state().audit), 0)
    assert_true(fake.ops().is_empty(), "no state is written")
    assert_equal(len(fake.audit()), 0)

    fake.heal()
    assert_equal(_open_line(store).seq, 1)


# Proves: an audit-only line waits for a change pending in memory: while the store cannot commit, the line is refused
# `AuditUnavailable` and nothing lands; once it can, the pending change lands first and the line after it, in their
# numbers' order, and the committed ring holds the change only.
# Catches: a console line committed ahead of an earlier change (its number above the pending one's, which would then be
# passed over as already in the audit), or one appended while the change before it is still unwritten.
def test_an_audit_only_line_lands_after_what_is_pending() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.refuse(audit_failure())
    var open = store.open_change(Write.AFTER_MEMORY)
    var raise_ = store.land(open^, AuditEntry.new("coordinator", "mark_bad"))
    assert_true(store.halt_unwritten())

    assert_true(_is_audit_unavailable(store), "refused while the raise is pending")
    assert_equal(len(fake.audit()), 0)

    fake.heal()
    var line = _open_line(store)
    assert_equal(raise_.seq, 1)
    assert_equal(line.seq, 2)
    var landed = fake.audit()
    assert_equal(len(landed), 2)
    assert_equal(landed[0].seq, 1)
    assert_equal(landed[0].action, "mark_bad")
    assert_equal(landed[1].seq, 2)
    assert_equal(landed[1].action, "console_open")
    assert_equal(len(fake.ops().audit), 1)
    assert_equal(fake.ops().audit[0].seq, 1)
    assert_false(store.halt_unwritten())


# Proves: whatever keeps an audit-only line out of the store, a commit that fails for its audit or for the store as a whole,
# the append answers `AuditUnavailable`, the one error its caller acts on, and keeps nothing.
# Catches: a store failure answered as another error, which a console call would map to a refusal other than
# `audit_unavailable`, or treat as written.
def test_every_failure_of_an_audit_only_line_is_audit_unavailable() raises:
    var whys = List[BackendError]()
    whys.append(store_failure())
    whys.append(audit_failure())
    for why in whys:
        var fake = Fake()
        var store = ops_on_fake(fake, OpsState())
        fake.refuse(why.copy())
        assert_true(_is_audit_unavailable(store))
        assert_equal(len(fake.audit()), 0)
        assert_equal(fake.commits(), 0)


# Proves: a store failure is answered as `AuditUnavailable` carrying the store error's text, and a failure of the audit alone
# is answered as itself, its text unchanged.
# Catches: an error text that the console call would then show an operator without saying what kept the line out.
def test_an_audit_only_failure_says_what_kept_the_line_out() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.refuse(store_failure())
    var text = String()
    try:
        _ = _open_line(store)
    except why:
        text = String(why)
    assert_equal(
        text,
        "the audit file could not be appended to, so the change is not made: fake: the fake refuses this commit",
    )
    fake.refuse(audit_failure())
    text = String()
    try:
        _ = _open_line(store)
    except why:
        text = String(why)
    assert_equal(
        text,
        "the audit file could not be appended to, so the change is not made: the fake refuses this commit's audit",
    )


# Proves: more audit-only lines than the ring holds push no change out of it: after a change and `AUDIT_RING + 1` console
# lines, the ring is that one change, and every line is in the audit, numbered in turn.
# Catches: console lines that enter the ring, where a burst of them would push the operators' changes out of `/v1/status`.
def test_a_burst_of_audit_only_lines_pushes_no_change_out_of_the_ring() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var include = _make(store, "alice", "include")
    for _ in range(AUDIT_RING + 1):
        _ = _open_line(store)
    var ring = store.state().audit.copy()
    assert_equal(len(ring), 1)
    assert_true(ring[0] == include)
    var lines = fake.audit()
    assert_equal(len(lines), AUDIT_RING + 2)
    for i in range(len(lines)):
        assert_equal(lines[i].seq, UInt64(i + 1))


# Proves: every audit-only action is appended as a line of the one shape: five keys in the order `seq`, `at_unix`, `by`,
# `action`, `detail`, a detail of `node_id` and `reason` alone, which the release before's reader (lenient about keys it does
# not know) takes as the number, name, action, node and reason it was written with; the lines are numbered in the order of
# `AuditOnly.all()`, with the actions the design names; and the operations state is left as it was by all of them.
# Catches: an audit-only line in a shape the release before cannot page or number on from, a new key in a line, and a state
# that the console's lines change.
def test_the_previous_release_still_reads_every_file_this_release_writes() raises:
    var fake = Fake()
    var store = _store(fake)
    _ = _make(store, "alice", "include")
    var held = fake.ops()
    for action in AuditOnly.all():
        _ = store.append_audit_only(
            action, Named(String("alice")), Optional[String]("node-02"), Optional[String]("why")
        )
    assert_true(fake.ops() == held)
    var lines = fake.audit()
    assert_equal(len(lines), 7)
    var actions = List[String]()
    for i in range(1, len(lines)):
        var text = write_text(lines[i].to_json())
        var document = parse_document(text)
        assert_equal(String(",").join(object_keys(document)), "seq,at_unix,by,action,detail")
        var detail = member(document, "detail", True).value().copy()
        assert_equal(String(",").join(object_keys(detail)), "node_id,reason")
        var old = AuditLine.from_json(document, False)
        assert_equal(old.by, "alice")
        assert_equal(old.detail.node_id.value(), "node-02")
        assert_equal(old.detail.reason.value(), "why")
        assert_equal(old.seq, UInt64(i + 1))
        actions.append(old.action.copy())
    var want = List[String]()
    want.append(String(CONSOLE_OPEN))
    want.append(String(CONSOLE_CLOSE))
    want.append(String(CONSOLE_DENIED))
    want.append(String(POWER_ACTION))
    want.append(String(BOOT_DEVICE_SET))
    want.append(String(CONSOLE_COORDINATOR_START))
    assert_equal(String(",").join(actions), String(",").join(want))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
