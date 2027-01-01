# =============================================================================
# test_core_builders.mojo -- what a `Core`'s builders change, the features its gRPC answer offers, and its clock's mode.
# =============================================================================
#
# Ports in part `ssh_v1_is_offered_unnamed_only_with_a_ca_and_while_advertised` of crates/hostkeeper-coordinator/src/grpc/tests/
# ssh_offer.rs: its `offering` checks (`Coordinator::offering` of service.rs, which grpc/agent.rs calls with the features a
# heartbeat announced and those its answer agreed), over a `Core` built with `with_features` and `with_ssh_ca`. New behaviour
# tests: `with_commit` names the commit a convergence reports (the Rust reads the build's commit, so it has no builder), and
# `Time.is_manual` says which clock a `Core` reads.
#
# Not ported: the host-health feature of that test's lists and its coordinator that advertises fewer features (the `offered`
# checks at its end are test_features.mojo's), and the gRPC answer `offering` fills (the route the other tests of ssh_offer.rs
# drive), which is step H11's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import ORDER_FEATURE

from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.verdict_store import VerdictFile

from hostkeeper_decide.consts import FORCE_ROLLBACK_FEATURE

from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.consts import MAINTENANCE_FEATURE, SSH_FEATURE
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.core_read import convergence_of_def
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import UNIX, WEB, web_db_services


def _core() raises -> Core[Fake]:
    """A coordinator over an empty fake backend on the manual clock, running `web` and `db`."""
    var fake = Fake()
    var ops = OpsStore[Fake].over(fake.copy(), fake.ops())
    var desired = DesiredStore[Fake].over(fake.copy(), fake.desired())
    var verdicts = VerdictFile[Fake].over(fake.copy(), fake.verdicts())
    return Core[Fake](ops^, desired^, verdicts^, Time.manual(UNIX)).with_services(web_db_services())


def _names(first: String, second: String = "", third: String = "", fourth: String = "") -> List[String]:
    var out = List[String]()
    if first.byte_length() > 0:
        out.append(first.copy())
    if second.byte_length() > 0:
        out.append(second.copy())
    if third.byte_length() > 0:
        out.append(third.copy())
    if fourth.byte_length() > 0:
        out.append(fourth.copy())
    return out^


def _text(names: List[String]) -> String:
    """The names joined by a comma, so two lists are compared in one text."""
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


def _advertised() -> List[String]:
    """A list of four features in an order of the test's own: two the coordinator offers unnamed (`ssh-v1` only with a CA) and
    two it sends only to an agent that named them."""
    return _names(
        String(ORDER_FEATURE), String(SSH_FEATURE), String(FORCE_ROLLBACK_FEATURE), String(MAINTENANCE_FEATURE)
    )


# Proves: the features of a gRPC answer are, in the coordinator's order, those the answer agreed and those it offers unnamed:
# `order-v1` only once agreed, `force-rollback-v1` and `maintenance-v1` always, `ssh-v1` only while the coordinator holds an SSH
# user CA (or once agreed); an agent that announced no feature is answered none, whatever was agreed.
# Catches: an `ssh-v1` offered without a CA (the daemon would then be sent no access), a feature the agent never named sent to
# it, a list in the agent's order rather than the coordinator's, and features answered to an agent that announces none.
def test_the_answer_offers_what_was_agreed_and_what_is_offered_unnamed_in_the_coordinators_order() raises:
    """The answer offers what was agreed and what is offered unnamed, in the coordinator's order."""
    var announced = _names(String("anything-v1"))
    var none = List[String]()

    var plain = _core().with_features(_advertised()).with_ssh_ca(False)
    var rollback = String(FORCE_ROLLBACK_FEATURE)
    var maintenance = String(MAINTENANCE_FEATURE)
    var order = String(ORDER_FEATURE)
    var ssh = String(SSH_FEATURE)
    assert_equal(_text(plain.offering(announced, none)), _text(_names(rollback, maintenance)))
    var agreed = _names(maintenance, order)
    assert_equal(_text(plain.offering(announced, agreed)), _text(_names(order, rollback, maintenance)))
    assert_equal(_text(plain.offering(announced, _names(ssh))), _text(_names(ssh, rollback, maintenance)))
    assert_equal(len(plain.offering(none, agreed)), 0)

    var with_ca = _core().with_features(_advertised()).with_ssh_ca(True)
    assert_equal(_text(with_ca.offering(announced, none)), _text(_names(ssh, rollback, maintenance)))


# Proves: a coordinator reports the commit it was built from in a convergence once `with_commit` names it, and `unknown` before.
# Catches: a builder that leaves the commit as it was, so CI cannot tell which build answered.
def test_a_convergence_reports_the_commit_the_coordinator_was_built_with() raises:
    """A convergence reports the commit the coordinator was built with."""
    var seams = NoSeams()
    var plain = _core()
    var def_ = plain.services.get(String(WEB)).value().copy()
    assert_equal(convergence_of_def(plain, seams, def_).commit, "unknown")
    var named = _core().with_commit(String("0123abcd"))
    assert_equal(convergence_of_def(named, seams, def_).commit, "0123abcd")


# Proves: a manual clock says a test drives it and the system clock says it does not, and only the manual one moves when told.
# Catches: a `Core` that cannot tell which clock it reads, so a test's clock and the system's are taken for each other.
def test_a_manual_time_says_it_is_manual_and_the_system_time_does_not() raises:
    """A manual time says it is manual and the system time does not."""
    var manual = Time.manual(UNIX)
    assert_true(manual.is_manual())
    manual.advance_secs(5)
    assert_equal(manual.elapsed_secs(), 5)
    assert_equal(manual.unix_now(), UNIX + 5)
    assert_false(Time.system().is_manual())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
