# =============================================================================
# test_edges.mojo -- the failure arms and boundaries the other tests leave: the
# file layer's errors, the store's I/O failures (a directory the daemon cannot
# write), the sort helpers, and the fakes' own refusals.
# =============================================================================
#
# New tests, not Rust ports; each holds one failure or boundary the Rust crate has
# through `?` and the std library.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import IoError, chmod, geteuid, join, mkdir, mkdir_p, symlink, unlink
from hostkeeper_steps.fakes import FakeClock, scratch

from hostkeeper_enroll._certs import pem_certificates, raw_cert
from hostkeeper_enroll._files import (
    exists,
    exists_s,
    hard_link,
    lstat_s,
    make_dir_0700,
    read_file_s,
    sorted_ascending,
)
from hostkeeper_enroll.claims import _sorted_unique
from hostkeeper_enroll.enroller import Enroller
from hostkeeper_enroll.enroller_types import EnrollError, Outcome
from hostkeeper_enroll.grpc import parse_target
from hostkeeper_enroll.fakes import (
    Action,
    FakeManaged,
    HOST,
    SharedClaims,
    ScriptedEntropy,
    ScriptedHooks,
    KeyWriteFails,
    World,
    failure,
    host_key,
    identity_of,
    is_file,
    open_failure,
    write_text,
)
from hostkeeper_enroll.fakes import exists as fake_exists
from hostkeeper_enroll.fakes_coordinator import (
    EventLog,
    FakeCoordinator,
    FakeWall,
    IssueSpec,
    contract_poll_message,
    not_after_of,
)
from hostkeeper_enroll.key import HostKey
from hostkeeper_enroll.renewal import RenewalState
from hostkeeper_enroll.store import PkiDir
from hostkeeper_enroll.store_types import Fault, FaultGate, KeyFrom, StoreError
from hostkeeper_enroll.trust import TrustError, check_dir
from hostkeeper_enroll.verify import _signed_by
from hostkeeper_enroll.wire import Claims, EnrollRequest, HostId, MacNonce, Poll, PollAnswer, RenewRequest


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), name)


def _request(key: HostKey) raises -> EnrollRequest:
    return EnrollRequest(key.csr_der(), Claims(), String("image-1"), Optional[HostId](), Optional[MacNonce]())


def _signed_poll(mut coordinator: FakeCoordinator, key: HostKey) raises -> PollAnswer:
    """Asks for a challenge and answers it, signed by `key`."""
    var id = key.request_id()
    var challenge = coordinator.poll(Poll(id, List[UInt8](), List[UInt8]()))
    var message = contract_poll_message(id, Span(challenge.nonce))
    var signature = key.sign(Span(message))
    return coordinator.poll(Poll(id, challenge.nonce.copy(), signature^))


# ---- the file layer ----------------------------------------------------------------------------------------------


# Proves a hard link of a missing file, or onto a name that exists, is an error, and a directory made where one exists or in a
# parent that is missing is an error. Catches a link or a directory made silently over another.
def test_a_link_or_directory_that_cannot_be_made_is_an_error() raises:
    var dir = _dir("edges_files")
    write_text(join(dir, "a"), "a")
    write_text(join(dir, "b"), "b")
    with assert_raises():
        hard_link(join(dir, "missing"), join(dir, "c"))
    with assert_raises():
        hard_link(join(dir, "a"), join(dir, "b"))
    hard_link(join(dir, "a"), join(dir, "c"))
    assert_true(is_file(join(dir, "c")))
    make_dir_0700(join(dir, "d"))
    with assert_raises():
        make_dir_0700(join(dir, "d"))
    with assert_raises():
        make_dir_0700(join(join(dir, "nowhere"), "d"))


# Proves a path below a regular file is an error for `exists`, `lstat`, and the store's wrappers (not "absent"), and a missing
# file read through the store's wrapper is a store error. Catches an unreadable path taken as a missing one.
def test_a_path_below_a_file_is_an_error_not_an_absence() raises:
    var dir = _dir("edges_below_file")
    write_text(join(dir, "f"), "f")
    var below = join(join(dir, "f"), "x")
    assert_false(exists(join(dir, "nothing")))
    with assert_raises():
        _ = exists(below)
    with assert_raises():
        _ = exists_s(below)
    with assert_raises():
        _ = lstat_s(below)
    with assert_raises():
        _ = read_file_s(join(dir, "nothing"))
    with assert_raises():
        check_dir(below, 0)
    assert_false(fake_exists(below))
    assert_false(is_file(below))
    assert_false(is_file(join(dir, "nothing")))


# Proves the sort helpers order what they are given: generation numbers ascending, addresses bytewise without duplicates.
# Catches a store that reads the newest generation as the last one listed.
def test_generation_numbers_and_addresses_are_sorted() raises:
    var numbers: List[UInt64] = [3, 1, 2, 10]
    var sorted_numbers = sorted_ascending(numbers^)
    assert_equal(len(sorted_numbers), 4)
    assert_equal(sorted_numbers[0], 1)
    assert_equal(sorted_numbers[1], 2)
    assert_equal(sorted_numbers[2], 3)
    assert_equal(sorted_numbers[3], 10)
    var names: List[String] = ["b", "a", "b", "c", "a"]
    var sorted_names = _sorted_unique(names^)
    assert_equal(len(sorted_names), 3)
    assert_equal(sorted_names[0], "a")
    assert_equal(sorted_names[1], "b")
    assert_equal(sorted_names[2], "c")


# ---- the store's failures ----------------------------------------------------------------------------------------
# The two tests that make a directory unwritable with `chmod` run as a user that is not root (the build action on the build
# farm runs them so) and fail under root, which ignores the modes of a directory.


def _needs_a_user_that_is_not_root() raises:
    """Fails when this process is root: root ignores the modes of a directory, so a `chmod` cannot make one unwritable."""
    var euid = geteuid()
    if euid == 0:
        raise Error(
            "this test cannot hold as root (euid " + String(euid) + "): root ignores the modes of a directory; run it as a"
            " user that is not root"
        )


def _generation(root: String, number: Int, complete: Bool) raises:
    var dir = join(root, "gen-" + String(number))
    mkdir(dir)
    chmod(dir, 0o700)
    if complete:
        write_text(join(dir, "COMPLETE"), "")


# Proves a lock file that cannot be opened (a directory is there) is a store I/O error. Catches a lock that is taken as held
# or ignored.
def test_a_lock_file_that_cannot_be_opened_is_an_io_error() raises:
    var root = join(_dir("edges_lock"), "pki")
    mkdir_p(join(root, ".lock"))
    var store = PkiDir.new(root)
    var kind = -1
    try:
        _ = store.open()
    except e:
        kind = e.kind
    assert_equal(kind, StoreError.IO)


# Proves a pki directory the daemon can no longer write refuses a new pending key and a new generation as I/O errors, and
# prune and recovery report the directory they cannot change. Catches a write that fails and is taken as done. It runs as a user
# that is not root (the farm's build action) and fails under root.
def test_a_pki_directory_that_cannot_be_written_fails_every_change() raises:
    _needs_a_user_that_is_not_root()
    var root = join(_dir("edges_readonly"), "pki")
    var store = PkiDir.new(root)
    var lock = store.open()
    _generation(root, 1, True)
    _generation(root, 2, True)
    symlink("gen-2", join(root, "current"))
    chmod(root, 0o500)
    var der: List[UInt8] = [1, 2, 3]
    var failures = List[Int]()
    try:
        store.write_pending_key(Span(der))
    except e:
        failures.append(e.kind)
    try:
        _ = store.write_generation(String("cert"), String("ca"), KeyFrom.pending())
    except e:
        failures.append(e.kind)
    try:
        store.prune(2)
    except e:
        failures.append(e.kind)
    chmod(root, 0o300)
    try:
        store.prune(2)
    except e:
        failures.append(e.kind)
    chmod(root, 0o700)
    _ = lock^
    assert_equal(len(failures), 4)
    for i in range(len(failures)):
        assert_equal(failures[i], StoreError.IO, String(i))


# Proves recovery that cannot remove an incomplete generation, or cannot point `current` at the newest complete one, fails as
# an I/O error. Catches a recovery that goes on after a step failed. It runs as a user that is not root (the farm's build
# action) and fails under root.
def test_recovery_that_cannot_change_the_directory_fails() raises:
    _needs_a_user_that_is_not_root()
    var root = join(_dir("edges_recover_remove"), "pki")
    var store = PkiDir.new(root)
    var lock = store.open()
    _generation(root, 1, True)
    _generation(root, 2, False)
    chmod(root, 0o500)
    var removed = -1
    try:
        store._recover()
    except e:
        removed = e.kind
    chmod(root, 0o700)
    assert_equal(removed, StoreError.IO)
    var other = join(_dir("edges_recover_link"), "pki")
    var second = PkiDir.new(other)
    var second_lock = second.open()
    _generation(other, 1, True)
    chmod(other, 0o500)
    var pointed = -1
    try:
        second._recover()
    except e:
        pointed = e.kind
    chmod(other, 0o700)
    assert_equal(pointed, StoreError.IO)
    _ = lock^
    _ = second_lock^


# ---- the enroller ------------------------------------------------------------------------------------------------


comptime _NoDraws = Enroller[
    FakeCoordinator, PkiDir, SharedClaims, ScriptedEntropy, FakeWall, FakeClock, FakeManaged
]


# Proves an enroller whose entropy is spent fails the step with the entropy's own text and posts nothing, and a confirmation
# of a generation fails when the store cannot prune. Catches a step that posts without a key and a confirmation that hides a
# store failure.
def test_the_enroller_reports_a_spent_entropy_and_a_store_that_cannot_prune() raises:
    var world = World.new("edges_enroller")
    var ports = world.ports_of(PkiDir.new(world.pki()), ScriptedEntropy(List[UInt8]()))
    var enroller = _NoDraws.open(world.settings(), ports^)
    var text = String()
    try:
        _ = enroller.run_once()
    except e:
        text = String(e)
    assert_true("no more draws" in text, text)
    assert_equal(len(world.coordinator.enrolls()), 0)
    _ = enroller^
    var other = World.new("edges_prune")
    var enrolled = other.enrolled()
    unlink(join(other.pki(), "current"))
    write_text(join(other.pki(), "current"), "gen-1")
    var refused = False
    try:
        enrolled.confirm_generation(1)
    except e:
        refused = e.kind == EnrollError.STORE
    assert_true(refused)


# Proves a request is posted again when the pending key changed under it: the posted request is of another key, so it is not the
# posted one. Catches a request taken as posted by the key of an earlier one.
def test_a_changed_pending_key_is_posted_again() raises:
    var world = World.new("edges_repost")
    var enroller = world.open()
    assert_true(enroller.run_once() == Outcome.pending())
    unlink(join(join(world.pki(), "pending"), "key"))
    assert_true(enroller.run_once() == Outcome.pending())
    var enrolls = world.coordinator.enrolls()
    assert_equal(len(enrolls), 2)
    assert_false(enrolls[0].csr_der == enrolls[1].csr_der)


# ---- the fakes ---------------------------------------------------------------------------------------------------


# Proves the helpers of the fakes refuse misuse: a step that did not fail, an outcome that stored nothing, an enroller that
# opened. Catches a helper that returns something when its premise is false.
def test_the_helpers_of_the_fakes_refuse_a_false_premise() raises:
    var world = World.new("edges_helpers")
    var enroller = world.open()
    with assert_raises():
        _ = failure(enroller)
    with assert_raises():
        _ = identity_of(Outcome.pending())
    _ = enroller^
    with assert_raises():
        _ = open_failure(world)


# Proves `enrolled` refuses a world that cannot give a first certificate: one already enrolled (its first step is idle) and
# one whose coordinator answers the second poll as still pending. Catches a helper that returns an enroller that never enrolled.
def test_enrolled_refuses_a_world_that_does_not_enroll() raises:
    var world = World.new("edges_enrolled_twice")
    var first = world.enrolled()
    _ = first^
    with assert_raises():
        _ = world.enrolled()
    var waiting = World.new("edges_enrolled_waiting")
    waiting.coordinator.set_signed_answer(Optional[PollAnswer](PollAnswer.pending()))
    with assert_raises():
        _ = waiting.enrolled()


# Proves the store that fails its key write hands a new generation to the directory it wraps. Catches a wrapper that changes
# more than the one write.
def test_the_key_failing_store_forwards_a_new_generation() raises:
    var store = KeyWriteFails(PkiDir.new(join(_dir("edges_forward"), "pki")))
    _ = store.open()
    var der: List[UInt8] = [1, 2, 3]
    store.pki.write_pending_key(Span(der))
    var stored = store.write_generation(String("cert"), String("ca"), KeyFrom.pending())
    assert_equal(stored.number, 1)


# Proves an endpoint is refused when its host has a character no name holds or a label that opens with a hyphen. Catches a name
# taken for a host because it has no space in it.
def test_an_endpoint_whose_host_is_no_name_is_refused() raises:
    with assert_raises():
        _ = parse_target(String("a$b:80"))
    with assert_raises():
        _ = parse_target(String("-a:80"))


# Proves the fake coordinator logs an Enroll, can drop its gate, hands out the real CA's certificate once it issues for it, and
# holds a time of zero for a certificate it cannot read. Catches a fake whose log, gate or CA reads are stale.
def test_the_fake_coordinator_logs_clears_its_gate_and_names_its_ca() raises:
    var world = World.new("edges_log")
    var coordinator = world.coordinator.copy()
    var log = EventLog()
    coordinator.set_log(Optional[EventLog](log.copy()))
    coordinator.set_gate(Optional[FaultGate](FaultGate.fail_at(Fault(Fault.PUBLISHED), 0)))
    coordinator.set_gate(Optional[FaultGate]())
    _ = coordinator.enroll(_request(host_key(0x31)))
    assert_equal(len(log.entries()), 1)
    assert_equal(log.entries()[0], "Enroll")
    coordinator.set_log(Optional[EventLog]())
    _ = coordinator.enroll(_request(host_key(0x31)))
    assert_equal(len(log.entries()), 1)
    assert_equal(not_after_of(String("not a certificate")), 0)
    var der = coordinator.use_real_ca()
    assert_true(coordinator.ca_der() == der)


# Proves the fake coordinator refuses a request it cannot read: a request that is no PKCS#10, a poll of a request it never saw,
# a renewal for a host it does not know and one signed by another key. Catches a fake that answers what a real one refuses.
def test_the_fake_coordinator_refuses_what_it_cannot_read() raises:
    var world = World.new("edges_refuse")
    var coordinator = world.coordinator.copy()
    with assert_raises():
        _ = coordinator.enroll(EnrollRequest(List[UInt8](), Claims(), String("i"), Optional[HostId](), Optional[MacNonce]()))
    var key = host_key(0x34)
    var id = key.request_id()
    var challenge = coordinator.poll(Poll(id, List[UInt8](), List[UInt8]()))
    var signature: List[UInt8] = [1]
    with assert_raises():
        _ = coordinator.poll(Poll(id, challenge.nonce.copy(), signature^))
    var host = HostId.new(String(HOST)).value().copy()
    var unknown = RenewRequest(host.copy(), key.csr_der())
    with assert_raises():
        _ = coordinator.renew(unknown)
    var enrolled = world.enrolled()
    var forged = RenewRequest(host.copy(), host_key(0x36).csr_der())
    with assert_raises():
        _ = world.coordinator.renew(forged)
    _ = enrolled^


# Proves a denial that is not a reason token stops the fake's Enroll and its signed Poll. Catches a fake that sends a denial
# the wire cannot hold.
def test_a_denial_that_is_no_reason_token_is_refused_by_the_fake() raises:
    var world = World.new("edges_denial")
    var coordinator = world.coordinator.copy()
    var key = host_key(0x37)
    _ = coordinator.enroll(_request(key))
    coordinator.deny(String("has spaces in it"))
    with assert_raises():
        _ = coordinator.enroll(_request(key))
    with assert_raises():
        _ = _signed_poll(coordinator, key)


# Proves the fake sends a certificate or a CA bundle as it was told, and a certificate it cannot alter is the fake's error.
# Catches an issue spec whose fields are ignored.
def test_the_issue_spec_of_the_fake_is_what_it_sends() raises:
    var world = World.new("edges_issue")
    var coordinator = world.coordinator.copy()
    var key = host_key(0x38)
    _ = coordinator.enroll(_request(key))
    coordinator.approve(String(HOST))
    var spec = IssueSpec()
    spec.bundle = ["one\n", "two\n"]
    coordinator.set_issue(Optional[IssueSpec](spec^))
    var answer = _signed_poll(coordinator, key)
    assert_true(answer.certificate.value().ca_bundle_pem == "one\ntwo\n")
    var other = World.new("edges_issue_alter")
    var second = other.coordinator.copy()
    var second_key = host_key(0x39)
    _ = second.enroll(_request(second_key))
    second.approve(String(HOST))
    var altered = IssueSpec()
    altered.cert_pem = Optional[String]("not a certificate")
    altered.tamper = IssueSpec.SIGNATURE_AS_SET
    second.set_issue(Optional[IssueSpec](altered^))
    with assert_raises():
        _ = _signed_poll(second, second_key)
    var third = World.new("edges_issue_pem")
    var plain = third.coordinator.copy()
    var third_key = host_key(0x3a)
    _ = plain.enroll(_request(third_key))
    plain.approve(String(HOST))
    var given = IssueSpec()
    given.cert_pem = Optional[String]("a certificate as given")
    plain.set_issue(Optional[IssueSpec](given^))
    var sent = _signed_poll(plain, third_key)
    assert_equal(sent.certificate.value().cert_pem, "a certificate as given")


# Proves the real CA refuses to issue for a host id it cannot parse, with the fake's error. Catches a fake that issues what the
# real CA would not.
def test_the_real_ca_behind_the_fake_refuses_a_host_id_it_cannot_parse() raises:
    var world = World.new("edges_real_ca")
    var coordinator = world.coordinator.copy()
    _ = coordinator.use_real_ca()
    var key = host_key(0x3b)
    _ = coordinator.enroll(_request(key))
    coordinator.approve(String("not a host id!"))
    with assert_raises():
        _ = _signed_poll(coordinator, key)


# Proves a scripted action that corrupts a file that cannot be written (its directory is missing) ends the loop before that step
# and `check` raises an error naming the file, and hooks before any action raise nothing. Catches a test's own mistake
# in naming the file passing as a loop that did what it was told.
def test_a_corrupt_action_that_cannot_write_its_file_is_an_error() raises:
    var world = World.new("edges_corrupt_action")
    var missing = join(join(_dir("edges_corrupt_missing"), "nowhere"), "cert.pem")
    var actions = List[Action]()
    actions.append(Action(1, Action.CORRUPT_FILE, missing))
    var hooks = ScriptedHooks(world, 3, actions^, RenewalState())
    hooks.check()
    assert_true(hooks.keep_going())
    assert_false(hooks.keep_going())
    assert_false(hooks.keep_going())
    var text = String()
    try:
        hooks.check()
    except e:
        text = String(e)
    assert_true(text.startswith("the action cannot corrupt the file " + missing + ": "))


# ---- verify ------------------------------------------------------------------------------------------------------


# Proves a signature is not accepted under a CA whose public key cannot be read. Catches a check that treats a key it cannot
# read as no objection.
def test_a_signature_does_not_verify_under_a_key_that_cannot_be_read() raises:
    var world = World.new("edges_verify")
    var certs = pem_certificates(world.coordinator.ca_pem())
    var raw = raw_cert(Span(certs[0]))
    var broken = raw.copy()
    broken.spki = [1, 2, 3]
    assert_false(_signed_by(raw, broken))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
