# =============================================================================
# test_names.mojo -- the words of an order, the errors of the link, the order and
# its verdict, and the job a worker runs.
# =============================================================================
#
# The port of crates/hostkeeper-link/tests/heartbeat/types.rs (an order cannot carry a
# command, a path or a URL; each word refused is named with its grammar; each link
# error says what failed; equal entries are equal orders) and of the identity test of
# certs.rs (a client identity never shows its key). The destructuring of an `Order` that
# makes the Rust test fail to compile when a free-text field is added has no Mojo
# counterpart: the test here reads each field of an order by its type instead.
#
# The Rust test of the period flag (`the_heartbeat_period_flag_defaults_to_15_seconds_and_refuses_0`)
# is held with the loop, which owns `LoopFlags`.
#
# Tests with no Rust counterpart, for what Mojo adds: the words of an error kind and the
# reading of komira's failure texts (`_errors`), the verbs and the verdict of `order`, the
# stop flag, and the result slot and the job of `order_job`, which stand in for Rust's
# channel and boxed closure.
# =============================================================================

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Class, Phase
from hostkeeper_proto.release import Location, Target as ReleaseTarget
from hostkeeper_steps._sys import IoError
from std.memory import ArcPointer
from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from sync import SpinMutex

from hostkeeper_link._errors import ErrorKind, is_certificate_refusal, kind_of_failure
from hostkeeper_link.names import MAX_ORDER_ID, OrderId, PackageDigest, Reason, WordError
from hostkeeper_link.order import (
    Acknowledged,
    DeferredReport,
    Entry,
    Order,
    OrderRef,
    OrderResult,
    Outcome,
    Reply,
    Target,
    Verb,
    answered,
)
from hostkeeper_link.order_job import OrderJob, ResultSlot, SlotRead, run_job
from hostkeeper_link.ports import (
    CertState,
    ClientIdentity,
    LinkError,
    Log,
    Oversize,
    OrderSink,
    ReplyFault,
    StopFlag,
    TrustFault,
    Unsendable,
)
from hostkeeper_link.words import Feature, Features


def _service(name: String) raises -> ServiceName:
    return ServiceName.parse(name)


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _order_id(id: String) raises -> OrderId:
    return OrderId.new(id)


def _digest() raises -> PackageDigest:
    return PackageDigest.new(String("0a") * 32)


def _reason(text: String) raises -> Reason:
    return Reason.new(text)


def _target(name: String, to: String) raises -> Target:
    return Target(_service(name), _version(to), _digest())


def _update(id: String, order_try: UInt64, name: String, to: String) raises -> Order:
    return Order(_order_id(id), order_try, Verb.update(_target(name, to)))


def _verdict(order: Order, outcome: Outcome) raises -> OrderResult:
    return OrderResult(order.reference(), order.target().value().version.copy(), outcome)


def _order_id_refused(text: String) -> Bool:
    try:
        _ = OrderId.new(text)
        return False
    except:
        return True


def _digest_refused(text: String) -> Bool:
    try:
        _ = PackageDigest.new(text)
        return False
    except:
        return True


def _reason_refused(text: String) -> Bool:
    try:
        _ = Reason.new(text)
        return False
    except:
        return True


def _service_refused(text: String) -> Bool:
    try:
        _ = ServiceName.parse(text)
        return False
    except:
        return True


def _version_refused(text: String) -> Bool:
    try:
        _ = Version.parse(text)
        return False
    except:
        return True


def _word_error(text: String, kind: Int) raises -> WordError:
    """The error `text` is refused with as the word of `kind`; raises when it is accepted."""
    try:
        if kind == WordError.ORDER_ID:
            _ = OrderId.new(text)
        elif kind == WordError.REASON:
            _ = Reason.new(text)
        else:
            _ = PackageDigest.new(text)
    except e:
        return e.copy()
    raise Error("accepted: " + text)


def _free_words() -> List[String]:
    """The words no grammar of an order lets through: a path, a URL, a command line, and the empty word."""
    var words = List[String]()
    words.append("/a/b")
    words.append("../up")
    words.append("https://example.com/x")
    words.append("run this now")
    words.append("a;b")
    words.append("")
    return words^


# Proves no word of an order, at any depth, can carry a command, a path or a URL: each field of an update order is a typed
# word (a service name, a version, a package digest, an optional index digest, an optional entry), and each word type refuses
# what a command, a path or a URL needs; the limits of the order id and of the digest are exact. Catches a word type that
# accepts free text, or a limit off by one.
def test_an_order_cannot_carry_a_command_path_or_url() raises:
    var order = _update("o-1", 1, "x", "2.0")
    var id: OrderId = order.id.copy()
    var order_try: UInt64 = order.order_try
    assert_equal(id.as_str(), "o-1")
    assert_equal(order_try, UInt64(1))
    var target = order.target().value().copy()
    var name: ServiceName = target.service.copy()
    var to: Version = target.version.copy()
    var package: PackageDigest = target.digest.copy()
    assert_equal(name.as_str(), "x")
    assert_equal(to.as_str(), "2.0")
    assert_equal(package.as_str(), String("0a") * 32)
    assert_false(Bool(target.index_digest))
    assert_false(Bool(target.entry))
    var reference = OrderRef(_order_id("o-1"), 1)
    assert_equal(reference.id.as_str(), "o-1")

    var words = _free_words()
    for i in range(len(words)):
        assert_true(_order_id_refused(words[i]), words[i])
        assert_true(_digest_refused(words[i]), words[i])
        assert_true(_service_refused(words[i]), words[i])
        assert_true(_version_refused(words[i]), words[i])
        assert_true(_reason_refused(words[i]), words[i])
    assert_true(_order_id_refused("a:b"))
    assert_true(_order_id_refused("."))
    assert_true(_order_id_refused(".."))
    assert_true(_order_id_refused(String("a") * (MAX_ORDER_ID + 1)))
    assert_equal(_order_id(String("a") * MAX_ORDER_ID).as_str().byte_length(), 64)
    assert_equal(_order_id("ord-1.2_x").as_str(), "ord-1.2_x")
    assert_true(_digest_refused(String("0A") * 32))
    assert_true(_digest_refused(String("0a") * 31))
    assert_true(_digest_refused(String("0g") * 32))
    assert_equal(_digest().as_str(), String("0a") * 32)
    assert_equal(_reason("drain_bound").as_str(), "drain_bound")
    assert_equal(Reason.busy().as_str(), "busy")
    assert_equal(Reason.deferred().as_str(), "deferred")


# Proves a refusal names the word refused and its grammar, word for word: the order id's, the reason's and the digest's.
# Catches a refusal that does not name the word refused or its grammar.
def test_each_word_refused_is_named_with_its_grammar() raises:
    assert_equal(
        String(_word_error("a b", WordError.ORDER_ID)),
        String('"a b" is not an order id: 1 to 64 bytes of A-Z, a-z, 0-9, `.`, `_` and `-`, not beginning with `.`'),
    )
    assert_true(_word_error("Busy", WordError.REASON) == WordError.reason("Busy"))
    assert_equal(
        String(WordError.reason("Busy")), String('"Busy" is not a reason: 1 to 64 bytes of a-z, 0-9 and `_`')
    )
    assert_equal(
        String(_word_error("abc", WordError.DIGEST)),
        String('"abc" is not a package digest: 64 lower-case hex digits'),
    )
    assert_true(WordError.digest("a") != WordError.digest("b"))


# Proves each way a heartbeat gets no reply says what failed, in the words of the Rust link: a transport failure by its kind,
# a refusal by its token, a reply by its fault, and a heartbeat that is not sent by what is wrong with it. Catches a link
# error, a reply fault or an oversize that says something else than what failed.
def test_each_link_error_says_what_failed() raises:
    assert_equal(
        String(LinkError.transport(ErrorKind.TIMED_OUT)), "the coordinator could not be reached: timed out"
    )
    assert_equal(
        String(LinkError.refused(_reason("forbidden"))), "the coordinator refused the heartbeat: forbidden"
    )
    assert_equal(
        String(LinkError.bad_reply(ReplyFault.UNKNOWN_KEY)),
        "the coordinator's reply is refused: it holds a key the daemon does not know",
    )
    assert_equal(
        String(LinkError.bad_reply(ReplyFault.OVER_BOUND)),
        "the coordinator's reply is refused: it is longer than the reply bound",
    )
    assert_equal(
        String(LinkError.bad_reply(ReplyFault.MALFORMED)), "the coordinator's reply is refused: it is not a reply"
    )
    assert_equal(
        String(LinkError.too_large(Oversize.services(20))),
        "the heartbeat is not sent: it lists 20 services, more than 16",
    )


# Proves the rest of the texts of the link's errors are the Rust ones word for word: an oversize by bytes, each unsendable
# fact, each trust fault. Catches a text of the heartbeat's refusals that drifts from the Rust link's.
def test_the_not_sent_errors_say_what_is_wrong_with_the_heartbeat() raises:
    assert_equal(
        String(LinkError.too_large(Oversize.bytes(16385))),
        "the heartbeat is not sent: it is 16385 bytes with every optional fact dropped, more than 16384",
    )
    assert_equal(
        String(LinkError.unsendable_fact(Unsendable.service_name("A b"))),
        'the heartbeat is not sent: the service name "A b" is not one the JSON heartbeat carries: 1 to 64 bytes of'
        " a-z, 0-9 and -",
    )
    assert_equal(
        String(Unsendable.version("x y")),
        'the version "x y" is not one the JSON heartbeat carries: a digit, then letters, digits and . + ~ -, at most'
        " 128 bytes",
    )
    assert_equal(
        String(LinkError.unsendable_fact(Unsendable.bytes(20000))),
        "the heartbeat is not sent: the encoded heartbeat is 20000 bytes, more than 16384",
    )
    assert_equal(
        String(LinkError.untrusted(TrustFault.NO_PINNED_CA)),
        "the heartbeat is not sent: no certificate of the CA bundle has the SHA-256 the daemon config pins",
    )
    assert_equal(
        String(TrustFault.SERVER_CERTIFICATE), "what answered is not the coordinator: its certificate is refused"
    )
    assert_equal(
        String(TrustFault.CLIENT_IDENTITY), "the client certificate and key are not a TLS identity"
    )
    assert_true(LinkError.transport(ErrorKind.TIMED_OUT).is_transport())
    assert_false(LinkError.untrusted(TrustFault.NO_PINNED_CA).is_transport())
    assert_true(LinkError.transport(ErrorKind.TIMED_OUT) != LinkError.transport(ErrorKind.BROKEN_PIPE))
    assert_true(LinkError.refused(Reason.busy()) == LinkError.refused(Reason.busy()))
    assert_true(LinkError.refused(Reason.busy()) != LinkError.refused(Reason.deferred()))
    assert_true(LinkError.bad_reply(ReplyFault.MALFORMED) != LinkError.bad_reply(ReplyFault.OVER_BOUND))
    assert_true(LinkError.too_large(Oversize.services(1)) != LinkError.too_large(Oversize.bytes(1)))
    assert_true(
        LinkError.unsendable_fact(Unsendable.bytes(1)) != LinkError.unsendable_fact(Unsendable.version("1"))
    )
    assert_true(
        LinkError.untrusted(TrustFault.NO_PINNED_CA) != LinkError.untrusted(TrustFault.CLIENT_IDENTITY)
    )
    assert_true(LinkError.transport(ErrorKind.TIMED_OUT) != LinkError.refused(Reason.busy()))


# Proves a client identity writes its certificate's length and never its key, and hands both back as they were given.
# Catches a private key that shows in a log line through its text.
def test_a_client_identity_never_shows_its_key() raises:
    var certificate = String("-----CERT-----").as_bytes()
    var key = String("secret key bytes").as_bytes()
    var pair = ClientIdentity(List[UInt8](certificate), List[UInt8](key))
    assert_equal(String(pair), "ClientIdentity { certificate: 14 bytes, key: redacted }")
    assert_equal(len(pair.certificate()), 14)
    assert_equal(len(pair.key()), 16)
    assert_true(pair.key() == List[UInt8](key))
    var state = CertState.enrolled(pair.copy())
    assert_equal(String(state), "Enrolled(ClientIdentity { certificate: 14 bytes, key: redacted })")
    var waiting = CertState.not_enrolled("/pki/current/pair")
    assert_equal(String(waiting), 'NotEnrolled { waiting_for: "/pki/current/pair" }')
    assert_true(state == CertState.enrolled(pair.copy()))
    assert_true(state != waiting)
    assert_true(pair != ClientIdentity(List[UInt8](certificate), List[UInt8]()))


def _release_entry(installer: String, bytes: UInt64) -> Entry:
    """An entry of the release message with `installer` and one location, for the tests of equality."""
    var locations = List[Location]()
    locations.append(Location("lan", "releases/web/2.0/web-tar"))
    return Entry(
        ReleaseTarget(
            installer,
            locations^,
            String("ab") * 32,
            bytes,
            None,
            None,
            None,
            None,
        )
    )


def _update_with(var entry: Optional[Entry]) raises -> Order:
    """`entry` on the update of `web` to 2.0, order `o-1` try 1."""
    var order = _update("o-1", 1, "web", "2.0")
    var target = order.target().value().copy()
    target.entry = entry^
    return Order(_order_id("o-1"), 1, Verb.update(target^))


# Proves an order carrying an entry equals its resend (an entry of the same bytes), and an entry that differs in one field
# (the installer, or the size) is another order, as is an order with no entry or an order with an entry against one with
# none. Catches orders compared without their entry, so a re-picked entry reads as the order already run; or compared by
# identity, so a resend reads as new.
def test_equal_entries_are_equal_orders_and_an_entry_differing_in_one_field_is_another_order() raises:
    var resend = _update_with(Optional[Entry](_release_entry("hostkeeper-archive", 4096)))
    assert_true(resend == _update_with(Optional[Entry](_release_entry("hostkeeper-archive", 4096))))
    assert_true(resend != _update_with(Optional[Entry](_release_entry("tarball", 4096))))
    assert_true(resend != _update_with(Optional[Entry](_release_entry("hostkeeper-archive", 4097))))
    assert_true(resend != _update_with(None))
    assert_true(_update_with(None) == _update_with(None))
    assert_equal(
        _release_entry("tarball", 1).as_target().installer, "tarball"
    )


# Proves the words of an error kind are the Rust 1.83 ones, one per kind. Catches a kind that reads as another word.
def test_the_error_kind_words_are_rusts() raises:
    assert_equal(String(ErrorKind.NOT_FOUND), "entity not found")
    assert_equal(String(ErrorKind.PERMISSION_DENIED), "permission denied")
    assert_equal(String(ErrorKind.CONNECTION_REFUSED), "connection refused")
    assert_equal(String(ErrorKind.CONNECTION_RESET), "connection reset")
    assert_equal(String(ErrorKind.CONNECTION_ABORTED), "connection aborted")
    assert_equal(String(ErrorKind.NOT_CONNECTED), "not connected")
    assert_equal(String(ErrorKind.BROKEN_PIPE), "broken pipe")
    assert_equal(String(ErrorKind.TIMED_OUT), "timed out")
    assert_equal(String(ErrorKind.UNEXPECTED_EOF), "unexpected end of file")
    assert_equal(String(ErrorKind.INVALID_DATA), "invalid data")
    assert_equal(String(ErrorKind.UNSUPPORTED), "unsupported")
    assert_equal(String(ErrorKind.OTHER), "other error")
    assert_true(ErrorKind.NOT_FOUND != ErrorKind.OTHER)


def _by_platform(linux: Int, macos: Int) -> Int:
    """`linux` on Linux, `macos` on a Mac: an error number the two number differently."""
    comptime if CompilationTarget.is_macos():
        return macos
    else:
        return linux


# Proves komira's failure texts are read as the kind Rust would report: a failed connect by its error number, a timeout by
# its words, an end of stream mid-response, any other text as other; the s2n error number of a handshake is not a system
# error number; and a handshake failure that names a certificate is a refusal of the peer's certificate. Catches a refused
# connection read as a timeout, an s2n number read as an errno, or a certificate refusal read as a transport failure.
def test_a_komira_failure_text_is_read_as_its_kind() raises:
    assert_true(kind_of_failure("connect failed (errno=" + String(_by_platform(111, 61)) + ")") == ErrorKind.CONNECTION_REFUSED)
    assert_true(kind_of_failure("connect failed (errno=" + String(_by_platform(104, 54)) + ")") == ErrorKind.CONNECTION_RESET)
    assert_true(kind_of_failure("connect failed (errno=" + String(_by_platform(110, 60)) + ")") == ErrorKind.TIMED_OUT)
    assert_true(kind_of_failure("connect failed (errno=32)") == ErrorKind.BROKEN_PIPE)
    assert_true(kind_of_failure("connect failed (errno=" + String(_by_platform(103, 53)) + ")") == ErrorKind.CONNECTION_ABORTED)
    assert_true(kind_of_failure("connect failed (errno=" + String(_by_platform(107, 57)) + ")") == ErrorKind.NOT_CONNECTED)
    assert_true(kind_of_failure("connect failed (errno=113)") == ErrorKind.OTHER)
    assert_true(kind_of_failure("connect timed out after 5000000us") == ErrorKind.TIMED_OUT)
    assert_true(kind_of_failure("HttpError[TIMEOUT]") == ErrorKind.TIMED_OUT)
    assert_true(kind_of_failure("CONNECT_TIMEOUT") == ErrorKind.TIMED_OUT)
    assert_true(kind_of_failure("HttpError[EOF_MID_RESPONSE]") == ErrorKind.UNEXPECTED_EOF)
    assert_true(kind_of_failure("HttpError[CONNECT_FAILED]") == ErrorKind.OTHER)
    assert_true(kind_of_failure("errno=") == ErrorKind.OTHER)
    assert_true(kind_of_failure("handshake failed (s2n_errno=111, msg='closed')") == ErrorKind.OTHER)
    assert_true(kind_of_failure("something else") == ErrorKind.OTHER)

    assert_true(is_certificate_refusal("handshake failed (s2n_errno=2, msg='Certificate is untrusted')"))
    assert_true(is_certificate_refusal("handshake failed (s2n_errno=3, msg='the chain is Untrusted')"))
    assert_false(is_certificate_refusal("handshake failed (s2n_errno=4, msg='Connection closed')"))
    assert_false(is_certificate_refusal("connect failed (errno=111)"))
    assert_false(is_certificate_refusal("a certificate was read"))

    assert_true(ErrorKind.of_io(IoError.os(2)) == ErrorKind.NOT_FOUND)
    assert_true(ErrorKind.of_io(IoError.os(13)) == ErrorKind.PERMISSION_DENIED)
    assert_true(ErrorKind.of_io(IoError.own(IoError.INVALID_DATA, "x")) == ErrorKind.INVALID_DATA)
    assert_true(ErrorKind.of_io(IoError.os(17)) == ErrorKind.OTHER)


# Proves the verbs of an order: the four that act on a target carry it, the three that name a service alone carry none, each
# names its service, and only the hookless update is forced. Catches a verb that loses its target or its service, or a
# forced order that reads as an ordinary one.
def test_each_verb_names_its_service_and_only_the_forced_update_is_forced() raises:
    var id = _order_id("o-1")
    var update = Order(id.copy(), 1, Verb.update(_target("a", "1.0")))
    var rollback = Order(id.copy(), 1, Verb.force_rollback(_target("b", "1.0")))
    var forced = Order(id.copy(), 1, Verb.force(_target("c", "1.0")))
    var install = Order(id.copy(), 1, Verb.install(_target("d", "1.0")))
    var uninstall = Order(id.copy(), 1, Verb.uninstall(_service("e")))
    var abort = Order(id.copy(), 1, Verb.abort(_service("f")))
    var clear = Order(id.copy(), 1, Verb.clear_record(_service("g")))
    var all = List[Order]()
    all.append(update.copy())
    all.append(rollback.copy())
    all.append(forced.copy())
    all.append(install.copy())
    all.append(uninstall.copy())
    all.append(abort.copy())
    all.append(clear.copy())
    var services = String("abcdefg")
    var words = List[String]()
    words.append("update")
    words.append("force_rollback")
    words.append("force")
    words.append("install")
    words.append("uninstall")
    words.append("abort")
    words.append("clear_record")
    for i in range(len(all)):
        assert_equal(all[i].service().as_str(), String(services[byte=i : i + 1]))
        assert_equal(String(all[i].verb.word()), words[i])
        assert_equal(Bool(all[i].target()), i < 4)
        assert_equal(all[i].is_forced(), i == 2)
        assert_true(all[i].reference() == OrderRef(id.copy(), 1))
    assert_true(update.verb.kind == Verb.UPDATE and rollback.verb.kind == Verb.FORCE_ROLLBACK)
    assert_true(forced.verb.kind == Verb.FORCE and install.verb.kind == Verb.INSTALL)
    assert_true(uninstall.verb.kind == Verb.UNINSTALL and abort.verb.kind == Verb.ABORT)
    assert_true(clear.verb.kind == Verb.CLEAR_RECORD)
    assert_true(update != rollback)
    assert_true(uninstall != abort)
    assert_true(update != Order(id.copy(), 2, Verb.update(_target("a", "1.0"))))
    assert_true(update != Order(_order_id("o-2"), 1, Verb.update(_target("a", "1.0"))))
    assert_true(update != Order(id.copy(), 1, Verb.update(_target("a", "2.0"))))


# Proves the outcomes keep their words and the retry time of a deferral, and no other outcome has one. Catches a deferral
# that loses its retry time, or another outcome that gains one.
def test_an_outcome_has_its_word_and_only_a_deferral_has_a_retry_time() raises:
    assert_equal(String(Outcome.succeeded()), "succeeded")
    assert_equal(String(Outcome.failed()), "failed")
    assert_equal(String(Outcome.deferred(1)), "deferred")
    assert_equal(Outcome.deferred(9).retry_after_secs().value(), UInt64(9))
    assert_false(Bool(Outcome.failed().retry_after_secs()))
    assert_false(Bool(Outcome.succeeded().retry_after_secs()))
    assert_true(Outcome.deferred(1) != Outcome.deferred(2))
    assert_true(Outcome.failed() == Outcome(Outcome.FAILED))
    assert_true(Outcome.succeeded() != Outcome.failed())


# Proves the answer to an order that arrived while another ran is a failure with the reason `busy` that names the target
# given, forced for the forced update alone; that a verdict is shaped by the features the coordinator advertised (a deferral
# is a failure before the commit point without `deferred-v1`, a halt a plain failure without `halt-v1`, anything else is
# kept); and that a verdict is told for the log as its outcome, reason and detail. Catches a busy verdict that is not a
# failure, a verdict shaped for a feature that was advertised, and a log line that drops the reason or the detail.
def test_a_busy_verdict_and_a_shaped_verdict_and_an_answer_for_the_log() raises:
    var order = _update("o-1", 1, "x", "2.0")
    var busy = OrderResult.busy(order, _version("2.0"))
    assert_true(busy.outcome == Outcome.failed())
    assert_equal(busy.reason.value().as_str(), "busy")
    assert_false(busy.forced)
    assert_true(busy.order == order.reference())
    var forced = Order(_order_id("o-2"), 1, Verb.force(_target("x", "2.0")))
    assert_true(OrderResult.busy(forced, _version("2.0")).forced)

    var halted = _verdict(order, Outcome.failed())
    halted.phase = Optional[Phase](Phase.HALT)
    var none = Features()
    assert_false(Bool(halted.shaped(none).phase))
    var with_halt = List[Feature]()
    with_halt.append(Feature.HALT_V1)
    assert_true(halted.shaped(Features.of(with_halt)).phase.value() == Phase.HALT)
    var failed = halted.copy()
    failed.phase = Optional[Phase](Phase.AFTER_COMMIT)
    assert_true(failed.shaped(none) == failed)
    var succeeded = _verdict(order, Outcome.succeeded())
    assert_true(succeeded.shaped(none) == succeeded)

    var deferred = _verdict(order, Outcome.deferred(600))
    var shaped = deferred.shaped(none)
    assert_true(shaped.outcome == Outcome.failed())
    assert_true(shaped.phase.value() == Phase.BEFORE_COMMIT)
    var with_deferred = List[Feature]()
    with_deferred.append(Feature.DEFERRED_V1)
    assert_true(deferred.shaped(Features.of(with_deferred)) == deferred)

    var told = _verdict(order, Outcome.failed())
    assert_equal(answered(told), "failed")
    told.reason = Optional[Reason](_reason("probe_failed"))
    assert_equal(answered(told), "failed: probe_failed")
    told.detail = Optional[String]("verify said no")
    assert_equal(answered(told), "failed: probe_failed (verify said no)")
    told.reason = None
    assert_equal(answered(told), "failed (verify said no)")


# Proves a verdict and a deferral are written as JSON with the wire's names and no space, the keys in byte order, `log_tail`
# only when it holds a line, and every optional field `null` when it is none. Catches a key renamed, a log tail written
# empty, or a text escaped other than as serde_json escapes it.
def test_a_verdict_and_a_deferral_are_json_with_the_wire_names() raises:
    var order = _update("o-1", 3, "x", "2.0")
    var result = _verdict(order, Outcome.failed())
    assert_equal(
        result.to_json(),
        '{"class":null,"detail":null,"forced":false,"order_id":"o-1","order_try":3,"outcome":"failed","phase":null,'
        '"reason":null,"retry_after_secs":null,"target":"2.0"}',
    )
    result.phase = Optional[Phase](Phase.GATE_RELEASE)
    result.class_ = Optional[Class](Class.RELEASE)
    result.reason = Optional[Reason](_reason("probe_failed"))
    result.detail = Optional[String]('verify said "no"')
    result.log_tail = List[String]()
    result.log_tail.append("GET /readyz: 503")
    assert_equal(
        result.to_json(),
        '{"class":"release","detail":"verify said \\"no\\"","forced":false,"log_tail":["GET /readyz: 503"],'
        '"order_id":"o-1","order_try":3,"outcome":"failed","phase":"gate_release","reason":"probe_failed",'
        '"retry_after_secs":null,"target":"2.0"}',
    )
    assert_equal(_verdict(order, Outcome.deferred(9)).to_json().find('"retry_after_secs":9').or_else(-1) >= 0, True)
    var report = DeferredReport(_version("2.0"), _reason("drain_bound"), 5)
    assert_equal(report.to_json(), '{"reason":"drain_bound","retry_after_secs":5,"target":"2.0"}')
    assert_true(report == DeferredReport(_version("2.0"), _reason("drain_bound"), 5))
    assert_true(report != DeferredReport(_version("2.0"), _reason("drain_bound"), 6))


# Proves two replies are equal when every part of them is, and differ in any one of them. Catches a reply compared without
# one of its parts, so a changed halt generation or acknowledgement reads as the reply already taken.
def test_replies_compare_by_every_part() raises:
    var a = Reply()
    var b = Reply()
    assert_true(a == b)
    b.order = Optional[Order](_update("o-1", 1, "x", "2.0"))
    assert_true(a != b)
    var c = Reply()
    c.features.append(Feature.GRPC_V1)
    assert_true(a != c)
    var d = Reply()
    d.halt_generations.append((_service("x"), UInt64(3)))
    var e = Reply()
    e.halt_generations.append((_service("x"), UInt64(4)))
    assert_true(d != e and d != a)
    var f = Reply()
    f.halt_generations.append((_service("y"), UInt64(3)))
    assert_true(d != f)
    var g = Reply()
    g.acknowledged.append(Acknowledged(_service("x"), OrderRef(_order_id("o-1"), 1)))
    assert_true(g != a)
    var h = Reply()
    h.health_written.append("e-1")
    assert_true(h != a)
    assert_true(d == d.copy())


# Proves a stop flag is one flag for its copies: stopped by a copy, it reads stopped from the original. Catches a flag that
# is copied by value, so a stop from another lane is never seen by the sleeper.
def test_a_stop_flag_is_shared_by_its_copies() raises:
    var flag = StopFlag()
    var copy = flag.copy()
    assert_false(flag.is_stopped())
    copy.stop()
    assert_true(flag.is_stopped())


struct _Said(Movable):
    var lock: SpinMutex
    var lines: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.lines = List[String]()


struct _Lines(Copyable, Log, Movable):
    """A log whose copies write to one list of lines."""

    var _said: ArcPointer[_Said]

    def __init__(out self):
        self._said = ArcPointer[_Said](_Said())

    def line(self, text: String):
        self._said[].lock.lock()
        self._said[].lines.append(text.copy())
        self._said[].lock.unlock()

    def lines(self) -> List[String]:
        self._said[].lock.lock()
        var out = self._said[].lines.copy()
        self._said[].lock.unlock()
        return out^


struct _Echo(Copyable, Movable, OrderSink):
    """An executor that answers every order with success, naming the target it was given."""

    var calls: Int

    def __init__(out self):
        self.calls = 0

    def execute(mut self, order: Order, target: Version) -> OrderResult:
        self.calls += 1
        return OrderResult(order.reference(), target.copy(), Outcome.succeeded())


# Proves a result slot hands a verdict over once, to every copy of the slot, reads empty before the worker ends, and reads
# abandoned for a job dropped without running; that an abandoned slot takes no late verdict and a taken one is not read twice.
# Catches a verdict lost between the worker and the loop, read twice, or taken from a job that was dropped.
def test_a_result_slot_hands_over_one_verdict_or_says_the_worker_ended_with_none() raises:
    var slot = ResultSlot()
    var order = _update("o-1", 1, "x", "2.0")
    assert_equal(slot.take().kind, SlotRead.EMPTY)
    slot.copy().put(_verdict(order, Outcome.succeeded()))
    var read = slot.take()
    assert_equal(read.kind, SlotRead.DONE)
    assert_true(read.result.value() == _verdict(order, Outcome.succeeded()))
    assert_equal(slot.take().kind, SlotRead.EMPTY)

    var dropped = ResultSlot()
    var job = OrderJob(order.copy(), _version("2.0"), "order o-1 try 1 of x", False, dropped.copy())
    job.abandon()
    assert_equal(dropped.take().kind, SlotRead.ABANDONED)
    dropped.put(_verdict(order, Outcome.succeeded()))
    assert_equal(dropped.take().kind, SlotRead.ABANDONED)
    dropped.abandon()
    assert_equal(dropped.take().kind, SlotRead.ABANDONED)

    var done = ResultSlot()
    done.put(_verdict(order, Outcome.failed()))
    done.abandon()
    assert_equal(done.take().kind, SlotRead.DONE)


# Proves a job's run: an update's verdict goes into its slot and nothing is logged, an abort's answer is logged under the
# order's name and the slot stays empty, and the executor is given the target the job names. Catches an abort whose answer is
# sent as a verdict, or an update whose verdict is only logged.
def test_a_job_puts_an_updates_verdict_in_its_slot_and_logs_an_aborts_answer() raises:
    var executor = _Echo()
    var log = _Lines()
    var update = _update("o-1", 1, "x", "2.0")
    var slot = ResultSlot()
    run_job(executor, log.copy(), OrderJob(update.copy(), _version("2.0"), "order o-1 try 1 of x", False, slot.copy()))
    var read = slot.take()
    assert_equal(read.kind, SlotRead.DONE)
    assert_equal(read.result.value().target.as_str(), "2.0")
    assert_equal(len(log.lines()), 0)

    var abort = Order(_order_id("o-2"), 1, Verb.abort(_service("x")))
    var abort_slot = ResultSlot()
    run_job(executor, log.copy(), OrderJob(abort^, _version("1.0"), "order o-2 try 1 of x", True, abort_slot.copy()))
    assert_equal(abort_slot.take().kind, SlotRead.EMPTY)
    var lines = log.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0], "order o-2 try 1 of x answered succeeded")
    assert_equal(executor.calls, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
