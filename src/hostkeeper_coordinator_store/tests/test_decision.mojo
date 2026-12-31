# =============================================================================
# test_decision.mojo -- a heartbeat's deciding transaction: the rows it reads, what it writes, how it opens.
# =============================================================================
#
# decision.rs has no test of its own in Rust (its transaction is the Postgres store's, tested in postgres/tests/decide.rs).
# These tests prove the logic it does hold: `Writes.is_empty`, what a `Decision` hands over and tells its transaction, how
# `finish` reaches the transaction, and the three ways a decision opens.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.decision import (
    BakeRow,
    Decision,
    HostRow,
    NoDecision,
    OpenDecision,
    Opened,
    OrderRow,
    Replaced,
    Rows,
    StageClaim,
    TryRow,
    Writes,
)
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import Facts, Fresh, OpsFresh, Part
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


struct _Log(Movable):
    var taken: List[Part]
    var finished: Int
    var last: Writes

    def __init__(out self):
        self.taken = List[Part]()
        self.finished = 0
        self.last = Writes()


struct _Open(OpenDecision):
    var log: ArcPointer[_Log]
    var refuse: Bool

    def __init__(out self, var log: ArcPointer[_Log], refuse: Bool):
        self.log = log^
        self.refuse = refuse

    def taken(mut self, part: Part):
        self.log[].taken.append(part)

    def finish(var self, writes: Writes) raises BackendError:
        self.log[].finished += 1
        self.log[].last = writes.copy()
        if self.refuse:
            raise BackendError.spent()


def _order(host: String, target: String, order_try: Int64) -> OrderRow:
    return OrderRow(host, "web", target, Optional[String](), 1700000000, order_try)


# Proves: a decision writes nothing at its end only when it has no ended, replaced, given or tried order.
# Catches: a decision with a change in one list that is taken for empty and not written.
def test_writes_are_empty_only_when_every_list_is() raises:
    assert_true(Writes().is_empty())
    var ended = Writes()
    ended.ended.append(_order("h", "1.0", 1))
    var replaced = Writes()
    replaced.replaced.append(Replaced(_order("h", "1.0", 1), _order("h", "1.0", 2)))
    var given = Writes()
    given.given.append(_order("h", "1.0", 1))
    var tries = Writes()
    tries.tries.append(TryRow("h", "web", 3))
    for one in [ended.copy(), replaced.copy(), given.copy(), tries.copy()]:
        assert_false(one.is_empty())
    assert_true(ended != Writes() and ended == ended.copy())
    assert_true(replaced != given)


# Proves: the fleet's rows compare field by field, each row kind on its own fields, and print as the Rust rows are named.
# Catches: a row equal to another that differs in one column (a bake's count, an order's try), which a conformance check of
# the rows read would then miss.
def test_the_fleet_rows_compare_on_every_column() raises:
    var bytes = List[UInt8]()
    bytes.append(123)
    var host = HostRow("h", "storage", bytes.copy(), 10, 9, "i1")
    assert_true(host == host.copy())
    assert_true(host != HostRow("h", "storage", bytes.copy(), 10, 9, "i2"))
    assert_true(host != HostRow("h", "storage", List[UInt8](), 10, 9, "i1"))
    assert_equal(String(host), "HostRow { host_id: h, role: storage, instance: i1 }")
    var bake = BakeRow("h", "web", "1.0", 3, 5)
    assert_true(bake == bake.copy() and bake != BakeRow("h", "web", "1.0", 4, 5))
    assert_equal(String(bake), "BakeRow { h, web, 1.0, 3 }")
    var order = _order("h", "1.0", 1)
    var uninstall = order.copy()
    uninstall.uninstall_id = Optional[String]("u1")
    assert_true(order == order.copy() and order != uninstall and order != _order("h", "1.0", 2))
    assert_equal(String(order), "OrderRow { h, web, 1.0, try 1 }")
    var tried = TryRow("h", "web", 1)
    assert_true(tried == tried.copy() and tried != TryRow("h", "web", 2))
    assert_equal(String(tried), "TryRow { h, web, 1 }")
    var rows = Rows()
    assert_true(rows == Rows())
    rows.now_unix = 5
    rows.quiet_until = 9
    rows.hosts.append(host.copy())
    rows.bakes.append(bake.copy())
    rows.orders.append(order.copy())
    rows.tries.append(tried.copy())
    assert_true(rows != Rows() and rows == rows.copy())


# Proves: a stage claim keeps its group, service, version, the stage it read and the stage it enters, and is equal to another
# only when all five are.
# Catches: a claim compared without its `from` stage, which would let a decision that read an older plan claim the stage.
def test_a_stage_claim_compares_on_every_field() raises:
    var claim = StageClaim(Optional[String]("g"), "web", "1.0", Optional[UInt64](1), 2)
    assert_true(claim == StageClaim(Optional[String]("g"), "web", "1.0", Optional[UInt64](1), 2))
    assert_true(claim != StageClaim(Optional[String](), "web", "1.0", Optional[UInt64](1), 2))
    assert_true(claim != StageClaim(Optional[String]("g"), "web", "1.0", Optional[UInt64](), 2))
    assert_true(claim != StageClaim(Optional[String]("g"), "web", "1.0", Optional[UInt64](1), 3))


def _fresh() -> Fresh:
    var fresh = Fresh()
    fresh.desired = Optional[DesiredHeld](DesiredHeld())
    fresh.ops = Optional[OpsFresh](OpsFresh(OpsState(), Facts()))
    fresh.verdicts = Optional[VerdictsHeld](VerdictsHeld())
    return fresh^


# Proves: a decision gives its rows, hands each part it read afresh over once and tells its transaction which part was taken,
# and nothing for a part it did not read; `finish` writes through the transaction, with the writes it is given, and a refusal
# is the transaction's error.
# Catches: a part handed over twice or not told to the transaction, a decision that finishes without its writes, and a refusal
# swallowed (a heartbeat then answered orders that were never written).
def test_a_decision_hands_over_what_it_read_and_finishes_in_its_transaction() raises:
    var log = ArcPointer[_Log](_Log())
    var rows = Rows()
    rows.now_unix = 77
    var decision = Decision[_Open](_Open(log.copy(), False), _fresh(), rows^)
    assert_equal(decision.rows().now_unix, 77)
    assert_true(decision.take_desired())
    assert_false(decision.take_desired())
    assert_true(decision.take_ops())
    assert_false(decision.take_ops())
    assert_true(decision.take_verdicts())
    assert_false(decision.take_verdicts())
    assert_equal(len(log[].taken), 3)
    assert_true(log[].taken[0] == Part.DESIRED and log[].taken[1] == Part.OPS and log[].taken[2] == Part.VERDICTS)
    var writes = Writes()
    writes.tries.append(TryRow("h", "web", 4))
    decision^.finish(writes)
    assert_equal(log[].finished, 1)
    assert_true(log[].last == writes)

    var refused = False
    var failing = Decision[_Open](_Open(log.copy(), True), Fresh(), Rows())
    try:
        failing^.finish(Writes())
    except e:
        refused = True
        assert_equal(String(e), "the token id is spent")
    assert_true(refused)
    assert_equal(log[].finished, 2)
    var none_open = NoDecision()
    none_open.taken(Part.OPS)
    none_open^.finish(Writes())


# Proves: a decision opens alone (a backend one process owns), busy (the gate is held) or deciding with the transaction, which
# is taken once.
# Catches: a busy gate read as a decision to make, and a decision that can be finished twice.
def test_a_decision_opens_alone_busy_or_deciding() raises:
    var alone = Opened[NoDecision].alone()
    assert_true(alone.kind == Opened[NoDecision].ALONE)
    assert_false(alone.take_decision())
    var busy = Opened[NoDecision].busy()
    assert_true(busy.kind == Opened[NoDecision].BUSY)
    assert_false(busy.take_decision())
    var log = ArcPointer[_Log](_Log())
    var deciding = Opened[_Open].deciding(Decision[_Open](_Open(log.copy(), False), Fresh(), Rows()))
    assert_true(deciding.kind == Opened[_Open].DECIDING)
    var one = deciding.take_decision()
    assert_true(one)
    assert_false(deciding.take_decision())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
