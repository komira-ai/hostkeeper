# =============================================================================
# test_renew_ask.mojo -- a renewal asked on the host (`hostkeeper renew` writes
# the pki directory's `RENEW`): the next step renews as the middle of the validity
# does, for the same key, and the ask goes once a generation is stored or the
# renewal is refused; any other failed step keeps it for the next.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/renew_ask.rs, all 11 tests,
# under the Rust names. `Faulty` is the Rust store of the same name.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, read_file, remove_tree, symlink, mkdir_p
from hostkeeper_steps.fakes import FakeClock
from hostkeeper_enroll.testcerts import T0, WEEK

from hostkeeper_enroll.enroller import Enroller
from hostkeeper_enroll.enroller_types import EnrollError, Outcome
from hostkeeper_enroll.fakes import (
    FakeManaged,
    HOST,
    SharedClaims,
    SharedEntropy,
    World,
    exists,
    failure,
    identity_of,
    write_text,
)
from hostkeeper_enroll.fakes_coordinator import FakeCoordinator, FakeWall, IssueSpec, csr_spki
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.store_types import KeyFrom, Store, StoreError, StoreLock, Stored
from hostkeeper_enroll.wire import Reason, RenewRequest

comptime RENEW = "RENEW"
"""The ask's file in the pki directory."""


struct Faulty(Movable, Store):
    """The pki directory, except that the ask cannot be read, or cannot be removed."""

    var pki: PkiDir
    var read_fails: Bool

    def __init__(out self, var pki: PkiDir, read_fails: Bool):
        self.pki = pki^
        self.read_fails = read_fails

    def open(self) raises StoreError -> StoreLock:
        return self.pki.open()

    def pending_key(self) raises StoreError -> Optional[List[UInt8]]:
        return self.pki.pending_key()

    def write_pending_key(self, pkcs8_der: Span[UInt8, _]) raises StoreError:
        self.pki.write_pending_key(pkcs8_der)

    def current(self) raises StoreError -> Optional[Stored]:
        return self.pki.current()

    def write_generation(self, cert_pem: String, ca_pem: String, key: KeyFrom) raises StoreError -> Stored:
        return self.pki.write_generation(cert_pem, ca_pem, key)

    def prune(self, used: UInt64) raises StoreError:
        self.pki.prune(used)

    def renewal_asked(self) raises StoreError -> Bool:
        if self.read_fails:
            raise StoreError.io(IoError.other("read failed"))
        return self.pki.renewal_asked()

    def clear_renewal(self) raises StoreError:
        raise StoreError.io(IoError.other("unlink failed"))


comptime _FaultyEnroller = Enroller[FakeCoordinator, Faulty, SharedClaims, SharedEntropy, FakeWall, FakeClock, FakeManaged]


def _pki_of(world: World) -> PkiDir:
    """The pki directory of `world`, as `hostkeeper renew` opens it."""
    return PkiDir.new(world.pki())


def _asked(world: World) -> Bool:
    """Whether the pki directory of `world` holds the ask."""
    return exists(world.pki() + "/" + RENEW)


def _renewed(outcome: Outcome) raises -> UInt64:
    """The generation `outcome` renewed to."""
    if outcome.kind != Outcome.RENEWED:
        raise Error("not renewed: " + String(outcome))
    return outcome.identity.value().generation


def _read(world: World, generation: UInt64, name: String) raises -> List[UInt8]:
    """The file `name` of generation `generation`."""
    return read_file(world.pki() + "/gen-" + String(generation) + "/" + name)


def _faulty(world: World, read_fails: Bool) raises -> _FaultyEnroller:
    """An enroller of `world`'s enrolled host over its pki directory made `Faulty`."""
    _ = world.enrolled()
    var store = Faulty(_pki_of(world), read_fails)
    return _FaultyEnroller.open(world.settings(), world.ports_with(store^))


def _ask(world: World) raises -> Optional[UInt64]:
    return _pki_of(world).ask_renewal()


def _ask_error(path: String) raises -> StoreError:
    """The error of an ask on the pki directory `path`; an error here when it is made."""
    var failed = Optional[StoreError]()
    try:
        _ = PkiDir.new(path).ask_renewal()
    except e:
        failed = Optional[StoreError](e^)
    if not failed:
        raise Error("the ask was written")
    return failed.take()


# Proves an asked renewal is the renewal of the middle now: a host enrolled at T0 and asked one second later renews at that
# step, signed by the key it holds, into generation 2 whose certificate is valid from the ask for a week and whose key is
# generation 1's; its request names the same host and key as the renewal the same host makes unasked at the middle of its
# validity; the ask is gone, and the next step does nothing. Catches an ask that waits for the middle of the validity,
# renews with a new key, or is left behind once answered.
def test_an_asked_renewal_is_the_renewal_of_the_middle_now() raises:
    var world = World.new("ask-renews")
    var enroller = world.enrolled()
    world.set_now(T0 + 1)
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(_ask(world).value(), 1)
    assert_true(_asked(world))

    var outcome = enroller.run_once()
    assert_equal(_renewed(outcome), 2)
    var identity = identity_of(outcome)
    assert_equal(identity.not_before, T0 + 1)
    assert_equal(identity.not_after, T0 + 1 + WEEK)
    assert_false(_asked(world), "the ask is answered")
    assert_true(_read(world, 2, "key") == _read(world, 1, "key"), "the key is kept")
    assert_true(_read(world, 2, "cert.pem") != _read(world, 1, "cert.pem"))
    var asked_request = world.coordinator.renews()
    assert_equal(len(asked_request), 1)
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 1)

    var unasked = World.new("ask-middle")
    var middle_enroller = unasked.enrolled()
    unasked.set_now(T0 + WEEK // 2)
    assert_equal(_renewed(middle_enroller.run_once()), 2)
    var middle = unasked.coordinator.renews()
    assert_equal(asked_request[0].host_id.as_str(), middle[0].host_id.as_str())
    assert_true(csr_spki(Span(asked_request[0].csr_der)) == csr_spki(Span(middle[0].csr_der)))
    assert_equal(middle[0].host_id.as_str(), HOST)


# Proves a refused renewal is the step's error and removes the ask, the next step asks nothing, and a second ask renews
# that same generation once the coordinator renews again. Catches a refused renewal that leaves the ask, so that the host
# asks the coordinator every five seconds for an answer it already has.
def test_a_refused_renewal_answers_the_ask() raises:
    var world = World.new("ask-refused")
    var enroller = world.enrolled()
    world.coordinator.set_renew_refusal(Reason.new(String("host_excluded")))
    _ = _ask(world)
    var refused = failure(enroller)
    assert_equal(String(refused), "renewal refused: host_excluded")
    assert_false(_asked(world))
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 1)

    world.coordinator.set_renew_refusal(Optional[Reason]())
    _ = _ask(world)
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_false(_asked(world))


# Proves an ask outlives a step that did not reach the coordinator: the step fails and the ask stays; once the coordinator
# is back, the next step renews and removes it. Catches an ask dropped by a step that did not reach the coordinator.
def test_an_ask_outlives_a_coordinator_out_of_reach() raises:
    var world = World.new("ask-down")
    var enroller = world.enrolled()
    world.coordinator.set_down(Optional[String]("connection refused"))
    _ = _ask(world)
    var failed = failure(enroller)
    assert_equal(String(failed), "the coordinator could not be reached: connection refused")
    assert_true(_asked(world))
    world.coordinator.set_down(Optional[String]())
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_false(_asked(world))


# Proves a certificate the host refuses to store (one that ended a week ago) fails the step, stores nothing and keeps the
# ask; once the coordinator issues as its profile says, the next step stores generation 2 and removes the ask. Catches an
# ask dropped by a certificate the host refused to store.
def test_an_ask_outlives_an_issued_certificate_refused() raises:
    var world = World.new("ask-stale")
    var enroller = world.enrolled()
    var stale = IssueSpec()
    stale.age = 2 * WEEK
    world.coordinator.set_issue(Optional[IssueSpec](stale^))
    _ = _ask(world)
    var refused = failure(enroller)
    assert_equal(refused.kind, EnrollError.REFUSED)
    assert_true(_asked(world))
    assert_true(world.current_is("gen-1"))
    world.coordinator.set_issue(Optional[IssueSpec]())
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_false(_asked(world))


# Proves a pki directory with no generation, before the request and while it waits for approval, answers `None` to an ask
# and gets no `RENEW`. Catches an ask written for a host with no certificate, which would renew the first generation the
# moment it is stored.
def test_an_ask_without_a_certificate_writes_nothing() raises:
    var world = World.new("ask-unenrolled")
    var enroller = world.open()
    assert_false(Bool(_ask(world)))
    assert_true(enroller.run_once() == Outcome.pending())
    assert_false(Bool(_ask(world)))
    assert_false(_asked(world))
    assert_true(world.names() == [".lock", "SCHEMA", "pending"])


# Proves an ask is refused, by its error, on a pki directory that is not there, one that is a link, one of a newer schema,
# and a path that is a file, and nothing is written. Catches an ask written where the daemon would not read it, or into a
# layout this release does not know.
def test_an_ask_on_a_directory_the_daemon_would_refuse_is_refused() raises:
    var world = World.new("ask-refusals")
    var missing = world.dir + "/missing"
    var error = _ask_error(missing)
    assert_equal(error.kind, StoreError.IO)
    assert_equal(String(error), String(StoreError.io(IoError.os(2))))
    assert_false(exists(missing))

    _ = world.enrolled()
    var link = world.dir + "/link"
    symlink(world.pki(), link)
    error = _ask_error(link)
    assert_equal(
        String(error),
        '"'
        + link
        + '" is not the daemon\'s own: a directory or key must be owned by it, not a link, and closed to group and'
        " others",
    )

    var file = world.dir + "/file"
    write_text(file, "")
    error = _ask_error(file)
    assert_equal(error.kind, StoreError.IO)

    write_text(world.pki() + "/SCHEMA", "2\n")
    error = _ask_error(world.pki())
    assert_equal(
        String(error),
        "the pki directory has schema 2, newer than schema 1 this release reads; it is left as it is",
    )
    assert_false(_asked(world))


# Proves a host whose certificate expired returns with its key, keeps the ask while that request waits for approval, and
# removes it when the returned generation is stored. Catches an ask that a host which cannot renew drops before it is
# answered.
def test_an_expired_host_keeps_the_ask_until_its_return_is_stored() raises:
    var world = World.new("ask-expired")
    var enroller = world.enrolled()
    world.set_now(T0 + WEEK + 1)
    assert_equal(_ask(world).value(), 1)
    assert_true(enroller.run_once() == Outcome.pending(), "returns")
    assert_equal(len(world.coordinator.renews()), 0)
    assert_true(_asked(world))
    world.coordinator.approve(String(HOST))
    var outcome = enroller.run_once()
    assert_equal(outcome.kind, Outcome.ENROLLED)
    assert_equal(identity_of(outcome).generation, 2)
    assert_false(_asked(world))


# Proves anything at `RENEW` that is not a regular file (a directory, a link) renews nothing and the step is idle. Catches
# anything at `RENEW` taken for an ask, which a removal could never clear (a directory) or which only leads elsewhere (a
# link).
def test_only_a_regular_file_is_an_ask() raises:
    var world = World.new("ask-not-file")
    var enroller = world.enrolled()
    mkdir_p(world.pki() + "/" + RENEW)
    assert_true(enroller.run_once() == Outcome.idle())
    remove_tree(world.pki() + "/" + RENEW)
    var elsewhere = world.dir + "/elsewhere"
    write_text(elsewhere, "")
    symlink(elsewhere, world.pki() + "/" + RENEW)
    assert_true(enroller.run_once() == Outcome.idle())
    assert_equal(len(world.coordinator.renews()), 0)


# Proves an ask made while the daemon is stopped, and a temporary file of one, are kept by the next open, the first step
# renews, and a later ask over the temporary file is written. Catches an ask lost across a daemon restart, or one that a
# torn ask blocks or that an open breaks.
def test_an_ask_made_while_the_daemon_is_stopped_is_answered_at_its_start() raises:
    var world = World.new("ask-stopped")
    _ = world.enrolled()
    assert_equal(_ask(world).value(), 1)
    write_text(world.pki() + "/RENEW.tmp", "")
    var enroller = world.open()
    assert_true(_asked(world))
    assert_true(exists(world.pki() + "/RENEW.tmp"), "the open leaves it")
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_false(_asked(world))
    assert_equal(_ask(world).value(), 2)
    assert_true(_asked(world))
    assert_false(exists(world.pki() + "/RENEW.tmp"))


# Proves a removal that fails leaves the renewal stored and reported, the step after it finds the ask and renews once more,
# and an ask that cannot be read fails the step with the store's error and renews nothing. Catches a renewal reported failed
# because its ask could not be removed, and an ask that cannot be read taken as none.
def test_a_failed_removal_renews_again_and_an_unreadable_ask_fails_the_step() raises:
    var world = World.new("ask-unlink")
    var enroller = _faulty(world, False)
    _ = _ask(world)
    assert_equal(_renewed(enroller.run_once()), 2)
    assert_true(_asked(world))
    assert_equal(_renewed(enroller.run_once()), 3)

    var other = World.new("ask-unreadable")
    var broken = _faulty(other, True)
    var failed = Optional[EnrollError]()
    try:
        _ = broken.run_once()
    except e:
        failed = Optional[EnrollError](e^)
    assert_equal(String(failed.value()), "cannot use the pki directory: read failed")
    assert_equal(len(other.coordinator.renews()), 0)


# Proves the store's own reads and removal of the ask fail with the system's error through a path that is a file, removing an
# ask that is a directory fails, and removing none is no error. Catches the store's reads and removal of the ask failing
# silently.
def test_the_store_reports_what_it_cannot_read_or_remove() raises:
    var world = World.new("ask-store")
    var file = world.dir + "/file"
    write_text(file, "")
    var store = PkiDir.new(file)
    var read_failed = False
    try:
        _ = store.renewal_asked()
    except e:
        read_failed = e.kind == StoreError.IO
    assert_true(read_failed)
    _ = world.enrolled()
    var pki = _pki_of(world)
    pki.clear_renewal()
    mkdir_p(world.pki() + "/" + RENEW)
    var remove_failed = False
    try:
        pki.clear_renewal()
    except e:
        remove_failed = e.kind == StoreError.IO
    assert_true(remove_failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
