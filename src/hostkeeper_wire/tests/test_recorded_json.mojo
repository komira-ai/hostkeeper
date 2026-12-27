# =============================================================================
# test_recorded_json.mojo -- the recorded heartbeats and answers of the Rust
# coordinator's fixtures, read by this package.
# =============================================================================
#
# The coordinator's own tests replay the sequences of
# crates/hostkeeper-coordinator/tests/fixtures/recorded/sequences (what kbf's
# update coordinator answered, step by step) and check the goldens of
# crates/hostkeeper-coordinator/tests/fixtures/api against the wire's `Answer`.
# These tests hold this package to the same files:
#
#   - each heartbeat step's body is read by `read_heartbeat`, with the legacy
#     service of recorded/flags.json, when the step's expect_status is 200, and
#     refused when it is 400;
#   - each expect_body of a 200 heartbeat step, and each kbf_body, is read as
#     an `Answer` and written back to the same bytes;
#   - the two goldens of api/ likewise, and answer-update-plain.json is also a
#     `ServiceReply` written to the same bytes.
#
# The files are the test's `test_data`: the sequences as recorded/sequences/,
# the goldens as api/.
# =============================================================================

from std.os import listdir
from std.pathlib import Path
from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.answer import Answer
from hostkeeper_wire.heartbeat_read import read_heartbeat
from hostkeeper_wire.reply import ServiceReply

comptime SEQUENCES = "recorded/sequences/"
"""The recorded sequences, one JSON file each."""
comptime GOLDENS = "api/"
"""The goldens of the two forms of an update answer."""
comptime LEGACY_SERVICE = "kbf"
"""The `legacy_service` of recorded/flags.json: the flags kbf's farm ran with."""


def _bytes(text: String) -> List[UInt8]:
    """The bytes of `text`, as the body of a request."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _read_file(path: String) raises -> String:
    return Path(path).read_text()


def _names_in(directory: String) raises -> List[String]:
    """The names of the files of `directory`, sorted."""
    var names = List[String]()
    var listed = listdir(directory)
    for i in range(len(listed)):
        names.append(String(listed[i]))
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var held = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = held^
            j -= 1
    return names^


def _heartbeat_is_read(body: String) -> Bool:
    """Whether `read_heartbeat` takes `body`, with the legacy service of the recorded farm."""
    try:
        _ = read_heartbeat(_bytes(body), Optional[String](String(LEGACY_SERVICE)))
    except:
        return False
    return True


def _answer_written_back(text: String, what: String) raises:
    """`text` is an answer, and is written back to the same bytes."""
    var answer: Answer
    try:
        answer = Answer.parse_json(text)
    except why:
        raise Error(what + ": not read as an Answer: " + String(why))
    assert_equal(answer.write(), text, what + ": the bytes written back")


@fieldwise_init
struct Counts(Copyable, Movable):
    """What the sequences held, summed over every file."""

    var heartbeats: Int
    var read: Int
    var refused: Int
    var answers: Int


def _check_step(file: String, index: Int, step: JsonValue, mut counts: Counts) raises:
    """One step of a sequence: only a heartbeat step is held to anything."""
    if step.get("call").as_string() != "heartbeat":
        return
    var label = file + " step " + String(index)
    counts.heartbeats += 1
    var status = Int(step.get("expect_status").as_int64())
    var is_read = _heartbeat_is_read(step.get("body").as_string())
    if status == 200:
        assert_true(is_read, label + ": a heartbeat the coordinator answered is not read")
        counts.read += 1
        _answer_written_back(step.get("expect_body").as_string(), label + " expect_body")
        counts.answers += 1
    elif status == 400:
        assert_false(is_read, label + ": a heartbeat the coordinator refused is read")
        counts.refused += 1
    else:
        raise Error(label + ": a heartbeat step with a status of neither 200 nor 400")
    if step.has("kbf_body"):
        _answer_written_back(step.get("kbf_body").as_string(), label + " kbf_body")
        counts.answers += 1


def test_every_recorded_heartbeat_is_read_as_the_coordinator_answered() raises:
    # Proves: each heartbeat step of the 30 recorded sequences is read by
    # read_heartbeat (legacy service kbf) when its expect_status is 200 and
    # refused when it is 400, and each answer it records (expect_body of a 200
    # step, kbf_body) is an Answer written back to the same bytes. Catches a
    # heartbeat the Rust coordinator takes that this package refuses (or one it
    # refuses that this package takes), and an answer this package reads or
    # writes in other bytes than the coordinator's.
    var files = _names_in(SEQUENCES)
    assert_true(len(files) >= 30, String(len(files)) + " sequences")
    var counts = Counts(0, 0, 0, 0)
    for i in range(len(files)):
        var document = parse_json_value(_read_file(String(SEQUENCES) + files[i]))
        var steps = document.get("steps")
        for j in range(steps.array_len()):
            _check_step(files[i], j, steps.element_at(j), counts)
    # The recorded steps are all the steps there are: a staged directory that
    # lost files would pass the loop above with nothing in it.
    assert_true(counts.heartbeats >= 170, String(counts.heartbeats) + " heartbeat steps")
    assert_true(counts.read >= 170, String(counts.read) + " heartbeats read")
    assert_true(counts.refused >= 1, String(counts.refused) + " heartbeats refused")
    assert_true(counts.answers >= 200, String(counts.answers) + " answers")
    assert_equal(counts.heartbeats, counts.read + counts.refused)


def _golden(name: String) raises -> String:
    """The golden `name` of api/, without its trailing newline."""
    var text = _read_file(String(GOLDENS) + name)
    while text.endswith("\n"):
        var cut = String(text[byte=0 : text.byte_length() - 1])
        text = cut^
    return text^


def test_the_two_goldens_are_read_as_answers_and_written_back() raises:
    # Proves: the plain golden (an agent that announces no feature) and the
    # order-v1 golden (the order terms right after the reply's keys, then
    # features) each read as an Answer and are written to the same bytes.
    # Catches a change of what this route has always written to an agent that
    # announces nothing, and of the order of the order terms.
    _answer_written_back(_golden("answer-update-plain.json"), "answer-update-plain.json")
    _answer_written_back(_golden("answer-update-order-v1.json"), "answer-update-order-v1.json")


def test_the_plain_golden_is_also_a_service_reply() raises:
    # Proves: answer-update-plain.json, an update of `web` to 2.0, reads as a
    # ServiceReply and is written to the same bytes, and the same text read as
    # an Answer is the same reply. Catches a service reply that writes its
    # service or version otherwise than the answer's reply keys.
    var text = _golden("answer-update-plain.json")
    var reply: ServiceReply
    try:
        reply = ServiceReply.parse_json(text)
    except why:
        raise Error(String("not read as a ServiceReply: ") + String(why))
    assert_equal(reply.write(), text)
    assert_true(reply.is_update())
    var answer: Answer
    try:
        answer = Answer.parse_json(text)
    except why:
        raise Error(String("not read as an Answer: ") + String(why))
    assert_true(answer.same_as_reply(reply))


def main() raises:
    test_every_recorded_heartbeat_is_read_as_the_coordinator_answered()
    test_the_two_goldens_are_read_as_answers_and_written_back()
    test_the_plain_golden_is_also_a_service_reply()
    print("test_recorded_json: PASS")
