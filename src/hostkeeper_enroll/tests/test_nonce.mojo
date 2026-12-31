# =============================================================================
# test_nonce.mojo -- the Mac nonce: the enroller reads the managed preferences in
# each step that enrolls, posts `Enroll` once more with the nonce they hold for
# its own request, then polls; and it posts nothing more for a file it cannot
# trust or use.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/tests/enroll/nonce.rs. The managed
# preferences are `fakes.FakeManaged`, a handle the test sets (`Managed`) and
# counts the reads of; the file checks of `ManagedFile` are tried on a file in a
# scratch directory. Where the Rust test of the log held the `Debug` text of the
# request, this holds that of the nonce and of what the profile says: the request
# type of this port has no text of its own.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import IoError, chmod, geteuid, join, symlink
from hostkeeper_steps.fakes import scratch

from hostkeeper_enroll.enroller import Enroller, RunHooks
from hostkeeper_enroll.enroller_types import (
    Enrollment,
    NOT_ENROLLED,
    Outcome,
    StepResult,
)
from hostkeeper_enroll.fakes import (
    FakeManaged,
    HOST,
    Managed,
    PlistEntry,
    World,
    WorldEnroller,
    managed_plist,
    nonce_plist,
    plist_document,
    write_text,
)
from hostkeeper_enroll.managed import (
    MANAGED_ENROLLMENT,
    ManagedError,
    ManagedFile,
    ManagedNonce,
    NoManaged,
    read_nonce,
)
from hostkeeper_enroll.renewal import RenewalState
from hostkeeper_enroll.trust import TrustError
from hostkeeper_enroll.wire import EnrollRequest, MAC_NONCE_BYTES, MacNonce, RequestId


def _first() -> List[UInt8]:
    """The nonce the tests' gate gives first."""
    return List[UInt8](length=MAC_NONCE_BYTES, fill=0x11)


def _second() -> List[UInt8]:
    """The nonce it gives when it issues again."""
    return List[UInt8](length=MAC_NONCE_BYTES, fill=0x22)


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _l1(a: List[UInt8]) -> List[List[UInt8]]:
    var out = List[List[UInt8]]()
    out.append(a.copy())
    return out^


def _l2(a: List[UInt8], b: List[UInt8]) -> List[List[UInt8]]:
    var out = _l1(a)
    out.append(b.copy())
    return out^


def _l3(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[List[UInt8]]:
    var out = _l2(a, b)
    out.append(c.copy())
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _pending_id(enroller: WorldEnroller) raises -> RequestId:
    var enrollment = enroller.enrollment()
    assert_equal(enrollment.kind, Enrollment.PENDING)
    return enrollment.key_sha256.value()


def _posted_nonces(world: World) -> List[List[UInt8]]:
    """The nonce bytes each `Enroll` the coordinator received carried, in order; empty for none."""
    var out = List[List[UInt8]]()
    var enrolls = world.coordinator.enrolls()
    for i in range(len(enrolls)):
        if enrolls[i].mac_nonce:
            out.append(enrolls[i].mac_nonce.value().as_bytes())
        else:
            out.append(List[UInt8]())
    return out^


def _expect_posts(world: World, expected: List[List[UInt8]]) raises:
    var got = _posted_nonces(world)
    assert_equal(len(got), len(expected))
    for i in range(len(got)):
        assert_true(got[i] == expected[i])


def _step(mut enroller: WorldEnroller) raises -> Outcome:
    return enroller.run_once()


def _without_nonce(request: EnrollRequest) -> EnrollRequest:
    return EnrollRequest(
        request.csr_der.copy(),
        request.claims.copy(),
        request.image.copy(),
        request.renewal_of.copy(),
        Optional[MacNonce](),
    )


def _set_nonce(world: World, id: RequestId, nonce: List[UInt8]):
    world.set_managed(Managed.with_bytes(nonce_plist(id.as_str(), nonce)))


# Proves a pending host posts once and polls; once the profile holds a nonce for its request, the next step posts the same
# request again with that nonce and then polls; the step after posts nothing more; and a nonce issued again is posted once
# more. Catches an enroller that never sends the nonce, sends it before polling is due, sends it at every step, or sends it
# changed.
def test_a_pending_host_reposts_once_with_the_nonce_for_its_request() raises:
    var world = World.new("nonce_repost")
    var enroller = world.open()
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    _expect_posts(world, _l1(List[UInt8]()))
    assert_equal(world.managed_reads(), 2)

    var id = _pending_id(enroller)
    _set_nonce(world, id, _first())
    var polls = len(world.coordinator.polls())
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    _expect_posts(world, _l2(List[UInt8](), _first()))
    var enrolls = world.coordinator.enrolls()
    assert_true(_without_nonce(enrolls[1]) == enrolls[0])
    assert_equal(len(world.coordinator.polls()), polls + 2)

    assert_equal(_step(enroller).kind, Outcome.PENDING)
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    assert_equal(len(_posted_nonces(world)), 2)

    _set_nonce(world, id, _second())
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    _expect_posts(world, _l3(List[UInt8](), _first(), _second()))


# Proves a repost whose request the coordinator approves because of the nonce is followed through: it answers the request
# decided and the same step's poll brings the certificate. Catches a repost whose approval is not followed through.
def test_a_nonce_approved_on_its_repost_is_enrolled_in_the_same_step() raises:
    var world = World.new("nonce_approved")
    var enroller = world.open()
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    world.coordinator.set_nonce_approves(Optional[String](String(HOST)))
    var id = _pending_id(enroller)
    _set_nonce(world, id, _first())
    var enrolled = _step(enroller)
    assert_equal(enrolled.kind, Outcome.ENROLLED)
    assert_equal(enrolled.identity.value().host_id.as_str(), String(HOST))
    _expect_posts(world, _l2(List[UInt8](), _first()))
    assert_equal(_step(enroller).kind, Outcome.IDLE)
    assert_equal(len(_posted_nonces(world)), 2)


def _first_step_then_close(world: World) raises -> RequestId:
    """A first enroller posts and is dropped at the end of the call; the id of its pending request."""
    var first = world.open()
    assert_equal(_step(first).kind, Outcome.PENDING)
    return _pending_id(first)


# Proves a daemon that starts with the profile already in place posts the nonce in its first post, and posts nothing again
# at the later steps. Catches a restarted daemon that posts twice, or whose first post carries no nonce.
def test_a_host_started_after_the_profile_posts_the_nonce_in_its_first_post() raises:
    var world = World.new("nonce_first_post")
    var id = _first_step_then_close(world)
    _set_nonce(world, id, _first())
    var enroller = world.open()
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    _expect_posts(world, _l2(List[UInt8](), _first()))


# Proves a nonce is not taken as posted when its post failed: a post that got no answer is made again, with the nonce, at
# the next step, and then not again. Catches a nonce lost with a failed post.
def test_a_nonce_post_that_failed_is_posted_at_the_next_step() raises:
    var world = World.new("nonce_lost")
    var enroller = world.open()
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    var id = _pending_id(enroller)
    _set_nonce(world, id, _first())
    world.coordinator.set_down(Optional[String]("connection refused"))
    var failed = False
    try:
        _ = _step(enroller)
    except:
        failed = True
    assert_true(failed)
    world.coordinator.set_down(Optional[String]())
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    _expect_posts(world, _l2(List[UInt8](), _first()))


comptime UNTRUSTED_CASES = 12


def _untrusted_name(at: Int) -> String:
    if at == 0:
        return "for another request"
    if at == 1:
        return "missing"
    if at == 2:
        return "not root's"
    if at == 3:
        return "writable by others"
    if at == 4:
        return "not a plist"
    if at == 5:
        return "not a dictionary"
    if at == 6:
        return "no nonce"
    if at == 7:
        return "a nonce that is not data"
    if at == 8:
        return "a short nonce"
    if at == 9:
        return "no request_id"
    if at == 10:
        return "a request_id that is not a string"
    return "a request_id in upper case"


def _untrusted(at: Int, own: RequestId) -> Managed:
    """The managed preferences a test cannot trust or use, number `at`, each with what makes it so."""
    var spki = _bytes_of("another key")
    var other = RequestId.of_spki(Span(spki))
    var nonce = PlistEntry.data("nonce", _first())
    var id = PlistEntry.string("request_id", own.as_str())
    var entries = List[PlistEntry]()
    if at == 0:
        return Managed.with_bytes(nonce_plist(other.as_str(), _first()))
    if at == 1:
        return Managed.missing()
    if at == 2:
        return Managed.not_roots()
    if at == 3:
        return Managed.writable()
    if at == 4:
        return Managed.with_bytes(_bytes_of("nonce = 1"))
    if at == 5:
        return Managed.with_bytes(plist_document("<array>\n<string>x</string>\n<string>y</string>\n</array>"))
    if at == 6:
        entries.append(id^)
        return Managed.with_bytes(managed_plist(entries))
    if at == 7:
        entries.append(PlistEntry.string("nonce", _repeat("11", 32)))
        entries.append(id^)
        return Managed.with_bytes(managed_plist(entries))
    if at == 8:
        var short = _first()
        _ = short.pop()
        return Managed.with_bytes(nonce_plist(own.as_str(), short))
    if at == 9:
        entries.append(nonce^)
        return Managed.with_bytes(managed_plist(entries))
    if at == 10:
        entries.append(nonce^)
        entries.append(PlistEntry.integer("request_id", 7))
        return Managed.with_bytes(managed_plist(entries))
    return Managed.with_bytes(nonce_plist(own.as_str().upper(), _first()))


# Proves a profile the enroller should not trust is ignored: for another request's nonce, a missing file, one not root's or
# writable by others, and each way the file is malformed, the step posts nothing more and is pending, and the operator's
# approval still enrolls the host. Catches such a profile being posted, or failing enrollment.
def test_the_daemon_ignores_a_profile_it_cannot_trust() raises:
    for at in range(UNTRUSTED_CASES):
        var what = _untrusted_name(at)
        var world = World.new("nonce_untrusted_" + String(at))
        var enroller = world.open()
        assert_equal(_step(enroller).kind, Outcome.PENDING, msg=what)
        world.set_managed(_untrusted(at, _pending_id(enroller)))
        assert_equal(_step(enroller).kind, Outcome.PENDING, msg=what)
        _expect_posts(world, _l1(List[UInt8]()))
        world.coordinator.approve(String(HOST))
        assert_equal(_step(enroller).kind, Outcome.ENROLLED, msg=what)
        assert_equal(world.managed_reads(), 3, msg=what)


# Proves a nonce is not read while the host is enrolled and its certificate valid: such a step enrolls nothing, so it
# reads nothing. Catches a profile read at every step.
def test_an_enrolled_host_does_not_read_the_profile() raises:
    var world = World.new("nonce_enrolled")
    var enroller = world.enrolled()
    var reads = world.managed_reads()
    assert_equal(_step(enroller).kind, Outcome.IDLE)
    assert_equal(world.managed_reads(), reads)


# Proves a host without managed preferences (Linux) enrolls as before: it posts once, polls, and is enrolled at approval,
# and nothing is read. Catches an enrollment changed for a host that has no profile.
def test_a_host_without_managed_preferences_enrolls_as_before() raises:
    var world = World.new("nonce_none")
    var ports = world.ports()
    ports.managed = Optional[FakeManaged]()
    var enroller = WorldEnroller.open(world.settings(), ports^)
    assert_equal(_step(enroller).kind, Outcome.PENDING)
    world.coordinator.approve(String(HOST))
    assert_equal(_step(enroller).kind, Outcome.ENROLLED)
    _expect_posts(world, _l1(List[UInt8]()))
    assert_equal(world.managed_reads(), 0)


struct _LoopHooks(Movable, RunHooks):
    """Records the loop's log, sets the profile when the host is pending, and ends the loop after three steps."""

    var lines: List[String]
    var steps: Int
    var managed: FakeManaged
    var id: Optional[RequestId]

    def __init__(out self, var managed: FakeManaged):
        self.lines = List[String]()
        self.steps = 0
        self.managed = managed^
        self.id = Optional[RequestId]()

    def log(mut self, line: String):
        self.lines.append(line.copy())

    def seen(mut self, step: StepResult, enrollment: Enrollment):
        if enrollment.kind == Enrollment.PENDING:
            var id = enrollment.key_sha256.value()
            self.managed.set(Managed.with_bytes(nonce_plist(id.as_str(), _first())))
            self.id = Optional[RequestId](id^)

    def keep_going(mut self) -> Bool:
        self.steps += 1
        return self.steps <= 3


# Proves no byte of a nonce is in what the daemon says: the loop's whole log, from the post through the repost with the
# nonce to the certificate, is its two lines; and the text of the nonce and of what the profile says shows none of it.
# Catches a byte of the nonce reaching a log or the audit.
def test_no_byte_of_a_nonce_reaches_a_log_or_the_audit() raises:
    var world = World.new("nonce_log")
    var enroller = world.open()
    world.coordinator.set_nonce_approves(Optional[String](String(HOST)))
    var hooks = _LoopHooks(world.managed.copy())
    var renewal = RenewalState()
    enroller.run_loop(hooks, renewal)
    assert_equal(len(hooks.lines), 2)
    assert_equal(hooks.lines[0], String(NOT_ENROLLED))
    assert_equal(hooks.lines[1], "enrolled as host:" + String(HOST) + " (generation 1)")
    _expect_posts(world, _l2(List[UInt8](), _first()))

    var nonce = MacNonce.new(_first()).value().copy()
    assert_equal(String(nonce), "MacNonce(..)")
    var id = hooks.id.value()
    var said = ManagedNonce(id, nonce.copy())
    assert_equal(
        String(said),
        'ManagedNonce { request_id: RequestId("' + id.as_str() + '"), nonce: MacNonce(..) }',
    )


def _binary_plist() -> List[UInt8]:
    """A binary property list of a dictionary of the nonce, the request id of the key `a key` and a key that is
    ignored."""
    return [
        0x62, 0x70, 0x6C, 0x69, 0x73, 0x74, 0x30, 0x30, 0xD3, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x5B,
        0x50, 0x61, 0x79, 0x6C, 0x6F, 0x61, 0x64, 0x55, 0x55, 0x49, 0x44, 0x55, 0x6E, 0x6F, 0x6E, 0x63,
        0x65, 0x5A, 0x72, 0x65, 0x71, 0x75, 0x65, 0x73, 0x74, 0x5F, 0x69, 0x64, 0x57, 0x69, 0x67, 0x6E,
        0x6F, 0x72, 0x65, 0x64, 0x4F, 0x10, 0x20,
        0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
        0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x11,
        0x5F, 0x10, 0x40,
        # 8fa3aab2faa9b79e0a0398da5b5abd0780142442a5be80b9a64608d718cb1fcd, the id of the key "a key".
        0x38, 0x66, 0x61, 0x33, 0x61, 0x61, 0x62, 0x32, 0x66, 0x61, 0x61, 0x39, 0x62, 0x37, 0x39, 0x65,
        0x30, 0x61, 0x30, 0x33, 0x39, 0x38, 0x64, 0x61, 0x35, 0x62, 0x35, 0x61, 0x62, 0x64, 0x30, 0x37,
        0x38, 0x30, 0x31, 0x34, 0x32, 0x34, 0x34, 0x32, 0x61, 0x35, 0x62, 0x65, 0x38, 0x30, 0x62, 0x39,
        0x61, 0x36, 0x34, 0x36, 0x30, 0x38, 0x64, 0x37, 0x31, 0x38, 0x63, 0x62, 0x31, 0x66, 0x63, 0x64,
        0x08, 0x0F, 0x1B, 0x21, 0x2C, 0x34, 0x57,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x9A,
    ]


def _read_error(bytes: List[UInt8]) raises -> ManagedError:
    var caught = Optional[ManagedError]()
    try:
        _ = read_nonce(Span(bytes))
    except e:
        caught = Optional[ManagedError](e)
    if not caught:
        raise Error("the file was accepted")
    return caught.value()


# Proves managed preferences are read right: a binary and an XML property list each give the nonce and the request id, keys
# beside the two are ignored, and each malformed file is refused with its reason, whose text carries no byte of the file.
# Catches a property list read in one form alone, and a refusal that names a byte of the file.
def test_the_managed_preferences_are_read_binary_or_xml() raises:
    var spki = _bytes_of("a key")
    var id = RequestId.of_spki(Span(spki))
    assert_equal(id.as_str(), "8fa3aab2faa9b79e0a0398da5b5abd0780142442a5be80b9a64608d718cb1fcd")
    var expected = ManagedNonce(id, MacNonce.new(_first()).value().copy())
    var binary = _binary_plist()
    assert_true(read_nonce(Span(binary)) == expected)
    var entries = List[PlistEntry]()
    entries.append(PlistEntry.data("nonce", _first()))
    entries.append(PlistEntry.string("request_id", id.as_str()))
    entries.append(PlistEntry.string("PayloadUUID", "ignored"))
    var xml = managed_plist(entries)
    assert_true(read_nonce(Span(xml)) == expected)

    var not_plist = _read_error(_bytes_of("nonce = 1"))
    assert_true(not_plist == ManagedError.not_plist())
    assert_equal(String(not_plist), "not a property list")

    var array = plist_document("<array>\n</array>")
    var not_dictionary = _read_error(array)
    assert_true(not_dictionary == ManagedError.not_dictionary())
    assert_equal(String(not_dictionary), "not a dictionary at its top level")

    var only_id = List[PlistEntry]()
    only_id.append(PlistEntry.string("request_id", id.as_str()))
    var no_nonce = _read_error(managed_plist(only_id))
    assert_true(no_nonce == ManagedError.missing(String("nonce")))
    assert_equal(String(no_nonce), "no nonce key")

    var bool_nonce = List[PlistEntry]()
    bool_nonce.append(PlistEntry.boolean("nonce", True))
    var not_data = _read_error(managed_plist(bool_nonce))
    assert_true(not_data == ManagedError.nonce_not_data())
    assert_equal(String(not_data), "its nonce is not data")

    var long = List[UInt8](length=MAC_NONCE_BYTES + 1, fill=0x11)
    var too_long = _read_error(nonce_plist(id.as_str(), long))
    assert_true(too_long == ManagedError.nonce_length(MAC_NONCE_BYTES + 1))
    assert_equal(String(too_long), "its nonce has 33 bytes, not 32")

    var only_nonce = List[PlistEntry]()
    only_nonce.append(PlistEntry.data("nonce", _first()))
    var no_id = _read_error(managed_plist(only_nonce))
    assert_true(no_id == ManagedError.missing(String("request_id")))
    assert_equal(String(no_id), "no request_id key")

    var short_id = String(id.as_str()[byte=1:64])
    var bad_id = _read_error(nonce_plist(short_id, _first()))
    assert_true(bad_id == ManagedError.request_id())
    assert_equal(String(bad_id), "its request_id is not 64 lower-case hex digits")


# Proves a nonce of the wrong length is no nonce, and one of 32 bytes keeps them. Catches a nonce of the wrong length made
# a nonce.
def test_a_mac_nonce_is_32_bytes() raises:
    assert_false(Bool(MacNonce.new(List[UInt8]())))
    assert_false(Bool(MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES - 1, fill=1))))
    assert_false(Bool(MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES + 1, fill=1))))
    var nonce = MacNonce.new(List[UInt8](length=MAC_NONCE_BYTES, fill=1))
    assert_true(Bool(nonce))
    assert_true(nonce.value().as_bytes() == List[UInt8](length=MAC_NONCE_BYTES, fill=1))


def _refused(file: ManagedFile) raises -> TrustError:
    var caught = Optional[TrustError]()
    try:
        _ = file.read()
    except e:
        caught = Optional[TrustError](e^)
    if not caught:
        raise Error("the file was read: " + file.path)
    return caught.take()


# Proves the managed preferences file is read only when the trusted account owns it and only it can write it: a file it
# owns is read; one another account owns, one the group can write, a link and a missing file are refused; and the host's
# file is the documented path, trusted for root. Catches the managed preferences file read without its checks.
def test_the_managed_file_is_read_only_when_root_trusts_it() raises:
    var dir = scratch(test_tmpdir(), "nonce_managed_file")
    var file = join(dir, "dev.hostkeeper.enrollment.plist")
    var me = geteuid()
    write_text(file, "bytes", 0o644)
    assert_true(ManagedFile(file, me).read() == _bytes_of("bytes"))
    var other = _refused(ManagedFile(file, me + 1))
    assert_equal(other.kind, TrustError.OWNER)
    assert_equal(other.found, me)
    assert_equal(other.wanted, me + 1)
    write_text(file, "bytes", 0o664)
    var loose = _refused(ManagedFile(file, me))
    assert_equal(loose.kind, TrustError.WRITABLE)
    assert_equal(loose.mode, 0o664)
    chmod(file, 0o600)
    var link = join(dir, "link.plist")
    symlink(file, link)
    assert_equal(_refused(ManagedFile(link, me)).kind, TrustError.IO)
    var missing = _refused(ManagedFile(join(dir, "missing.plist"), me))
    assert_equal(missing.kind, TrustError.IO)
    assert_equal(missing.cause.kind, IoError.NOT_FOUND)
    assert_true(ManagedFile.host() == ManagedFile(String(MANAGED_ENROLLMENT), UInt32(0)))
    assert_equal(String(MANAGED_ENROLLMENT), "/Library/Managed Preferences/dev.hostkeeper.enrollment.plist")
    assert_equal(_refused_none().kind, TrustError.NOT_REGULAR)


def _refused_none() raises -> TrustError:
    var caught = Optional[TrustError]()
    try:
        _ = NoManaged().read()
    except e:
        caught = Optional[TrustError](e^)
    if not caught:
        raise Error("no managed preferences were read")
    return caught.take()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
