# =============================================================================
# test_maintain_params.mojo -- the maintenance hook's parameters: the JSON of a `Maintain`, read within bounds, with its kinds in
# cutover order, and the words and wire values of the kinds.
# =============================================================================
#
# The port of the four parameter tests of crates/hostkeeper-daemon/tests/maintenance_hook_params.rs (the kinds in cutover order, each
# refusal at its bound, a field this release does not know, each kind's word and wire value) and nine new tests: the decoder is
# komira's proto3 JSON reader (lenient), not prost-reflect, so what the Rust gets from its reader is pinned here one case at a time.
# The refusals are word for word the Rust texts (`ParamsError.write_to`).
#
# Files read: `fixtures/maintenance/hook/maintain_params.json` (staged by the BUCK `test_data` of this file from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance), the params file the daemon's writer produces for a fixed `Maintain`, which
# a Rust test of the daemon (`the_params_the_daemon_writes_are_the_fixture_both_hooks_read`) compares with the writer's output byte for byte.
#
# Deviations from the Rust (the header of `hook_params` lists them): an unknown enum NAME inside `kinds` is refused as an unknown kind
# (prost-reflect drops the element); a key given twice or in both spellings is not a `Maintain`; a number written as a string is
# also read as an enum value.
#
# Tests:
#   test_the_parameters_give_the_kinds_in_the_order_of_a_cutover -- kinds given reboot, linux, xcode, macos come out macos, xcode,
#       linux, reboot, the `Maintain` keeps the order given, and a probe or a repair alone is read. Catches the kinds kept in the
#       order's order, or a field of the order dropped on the way to the kinds.
#   test_each_refusal_of_the_parameters_at_its_bound -- a run id of 0 or 65 bytes (64 taken), no kinds or five, an unspecified or
#       unknown kind, a kind twice, input that is not one JSON `Maintain` (empty, trailing text, a wrong type) and more than 64 KiB
#       (64 KiB taken), each with its exact text. Catches a bound off by one, an order with no kind run as done, an unknown kind
#       passed over.
#   test_a_field_this_release_does_not_know_is_passed_over -- an unknown member of any shape is passed over and the known ones are
#       read. Catches parameters refused whole for one added field, which fails every step of a run across a release that adds one.
#   test_each_kind_maps_to_its_wire_value_and_word -- each kind's word, its wire value both ways, `UNSPECIFIED` and an unknown value
#       are no kind, and the order of kinds is their wire order. Catches a kind read as another, which applies an update the order
#       did not name.
#   test_unknown_enum_name_in_kinds_is_refused -- a kind name this release does not know is `UNKNOWN_KIND`, not dropped. Catches a
#       run that applies fewer kinds than it was ordered and reports done.
#   test_a_key_given_in_both_spellings_is_not_maintain -- `runId` with `run_id`, and a key twice, are refused; the proto's own
#       spelling alone is read. Catches a run id chosen by the order of two keys.
#   test_integer_enum_values_and_u64_strings_are_read -- enums as numbers or as numbers in strings, 64-bit integers as strings, every
#       field of a full `Maintain`. Catches a writer that a reader of the same JSON refuses.
#   test_invalid_utf8_and_deep_nesting_are_not_maintain -- a byte that is no UTF-8 inside a string and a value nested past the
#       decoder's levels are not a `Maintain`, nesting below them is read. Catches a decoder that panics or loops on hostile input.
#   test_a_params_file_the_rust_daemon_wrote_is_read -- the checked-in params file is read through `FileInput` into the `Maintain`
#       the daemon's test builds. Catches the hook and the daemon's writer drifting apart in the form of the parameters.
#   test_the_file_read_is_bounded_and_names_what_failed -- a file of 70000 bytes is `TOO_LARGE`, a file that is not there is `READ`
#       with "{path}: ..." in the text. Catches a file read whole into memory, a missing file taken as no parameters.
#   test_new_checks_the_order_and_keeps_what_it_is_given -- `new` takes any linux scope, keeps the `Maintain` as given (a copy), and
#       checks run id, count, then each kind in the order given (the first wrong entry wins). Catches a check order that names the
#       wrong refusal.
#   test_maintain_of_leaves_every_other_field_at_its_default -- `maintain_of` gives action 0, scope 0, no deadline, no xcodes and the
#       defaults. Catches a field of a built `Maintain` set to a value the order never gave.
#   test_the_error_texts_and_equality -- every `ParamsError` word for word, equal only to itself. Catches a text that loses the
#       count or the kind it names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_proto.agent_maintenance import LinuxScope, MaintenanceKind
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon_maintenance.hook_input import BytesInput, FileInput
from hostkeeper_daemon_maintenance.hook_params import (
    MAINTAIN_MESSAGE,
    MAX_KINDS,
    MAX_PARAMS_BYTES,
    Kind,
    MaintainParams,
    ParamsError,
    maintain_of,
)
from hostkeeper_daemon_maintenance.testing_hook import kind_list

comptime MACOS = "MAINTENANCE_KIND_MACOS"
comptime XCODE = "MAINTENANCE_KIND_XCODE"
comptime LINUX = "MAINTENANCE_KIND_LINUX"
comptime REBOOT = "MAINTENANCE_KIND_REBOOT"
comptime PROBE = "MAINTENANCE_KIND_PROBE"
comptime REPAIR = "MAINTENANCE_KIND_REPAIR"
comptime NOT_MAINTAIN_TEXT = "the parameters are not the JSON of a hostkeeper.agent.v1.Maintain"


def _json(run_id: String, *kinds: String) -> String:
    """The JSON of a run of `kinds`, each given by its enum name."""
    var names = String()
    var first = True
    for kind in kinds:
        if not first:
            names += ","
        first = False
        names += String('"', kind, '"')
    return String('{"runId":"', run_id, '","kinds":[', names, "]}")


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _bytes_of(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _read(text: String) raises ParamsError -> MaintainParams:
    return MaintainParams.read(BytesInput.of_text(text))


def _refusal(text: String) -> Optional[ParamsError]:
    """The refusal of reading `text`, none when it reads."""
    try:
        _ = _read(text)
    except e:
        return Optional[ParamsError](e.copy())
    return None


def _refusal_of_new(kinds: List[Int]) -> Optional[ParamsError]:
    """The refusal of `MaintainParams.new()` of run-1 with the wire numbers `kinds`, none when it is taken."""
    var wires = List[MaintenanceKind]()
    for number in kinds:
        wires.append(MaintenanceKind(number))
    try:
        _ = MaintainParams.new(maintain_of("run-1", wires))
    except e:
        return Optional[ParamsError](e.copy())
    return None


def _expect(got: Optional[ParamsError], error: ParamsError, text: String) raises:
    assert_true(Bool(got), text)
    assert_equal(got.value(), error, text)
    assert_equal(String(error), text)


def test_the_parameters_give_the_kinds_in_the_order_of_a_cutover() raises:
    var params = _read(_json("run-1", REBOOT, LINUX, XCODE, MACOS))
    assert_equal(params.run_id(), "run-1")
    assert_equal(params.kinds(), kind_list(Kind.macos(), Kind.xcode(), Kind.linux(), Kind.reboot()))
    var given = params.maintain().kinds.copy()
    assert_equal(len(given), 4)
    assert_equal(given[0].number(), 4)
    assert_equal(given[1].number(), 3)
    assert_equal(given[2].number(), 2)
    assert_equal(given[3].number(), 1)
    assert_equal(_read(_json("run-1", PROBE)).kinds(), kind_list(Kind.probe()))
    assert_equal(_read(_json("run-1", REPAIR)).kinds(), kind_list(Kind.repair()))


def test_each_refusal_of_the_parameters_at_its_bound() raises:
    var at_bound = _repeat("r", 64)
    assert_equal(_read(_json(at_bound, LINUX)).run_id(), at_bound)
    var padded = _json("run-1", LINUX)
    padded += _repeat(" ", MAX_PARAMS_BYTES - padded.byte_length())
    assert_equal(padded.byte_length(), MAX_PARAMS_BYTES)
    assert_false(Bool(_refusal(padded)))
    padded += " "
    _expect(_refusal(padded), ParamsError.too_large(), "the parameters are more than 65536 bytes")
    _expect(_refusal(_json("", LINUX)), ParamsError.run_id(), "run_id is not 1 to 64 bytes")
    _expect(_refusal(_json(_repeat("r", 65), LINUX)), ParamsError.run_id(), "run_id is not 1 to 64 bytes")
    _expect(_refusal(_json("run-1")), ParamsError.kind_count(0), "kinds holds 0 entries, not 1 to 4")
    _expect(_refusal_of_new([1, 2, 3, 4, 1]), ParamsError.kind_count(5), "kinds holds 5 entries, not 1 to 4")
    _expect(
        _refusal(_json("run-1", "MAINTENANCE_KIND_UNSPECIFIED")),
        ParamsError.unknown_kind(),
        "kinds holds a kind this hook does not know",
    )
    _expect(_refusal_of_new([3, 99]), ParamsError.unknown_kind(), "kinds holds a kind this hook does not know")
    _expect(_refusal_of_new([3, 4, 3]), ParamsError.duplicate_kind(Kind.linux()), "kinds holds linux twice")
    _expect(_refusal(""), ParamsError.not_maintain(), NOT_MAINTAIN_TEXT)
    _expect(_refusal(_json("run-1", LINUX) + " x"), ParamsError.not_maintain(), NOT_MAINTAIN_TEXT)
    _expect(
        _refusal('{"runId":7,"kinds":["MAINTENANCE_KIND_LINUX"]}'),
        ParamsError.not_maintain(),
        NOT_MAINTAIN_TEXT,
    )


def test_a_field_this_release_does_not_know_is_passed_over() raises:
    var params = _read(
        '{"runId":"run-1","kinds":["MAINTENANCE_KIND_LINUX"],"addedLater":{"x":1},"linuxScope":"LINUX_SCOPE_ALL"}'
    )
    assert_equal(params.kinds(), kind_list(Kind.linux()))
    assert_equal(params.maintain().linux_scope.number(), 2)
    var shapes = _read(
        '{"a":[1,{"b":null}],"runId":"run-1","c":"text","kinds":["MAINTENANCE_KIND_REBOOT"],"d":true,"e":1.5}'
    )
    assert_equal(shapes.run_id(), "run-1")
    assert_equal(shapes.kinds(), kind_list(Kind.reboot()))


def test_each_kind_maps_to_its_wire_value_and_word() raises:
    var words: List[String] = ["macos", "xcode", "linux", "reboot", "probe", "repair"]
    var all = Kind.all()
    assert_equal(len(all), 6)
    for i in range(6):
        assert_equal(String(all[i]), words[i])
        assert_equal(all[i].name(), words[i])
        assert_equal(all[i].value, i + 1)
        assert_equal(all[i].wire().number(), i + 1)
        var back = Kind.from_wire(i + 1)
        assert_true(Bool(back))
        assert_equal(back.value(), all[i])
        if i > 0:
            assert_true(all[i - 1] < all[i])
            assert_false(all[i] < all[i - 1])
        assert_false(all[i] < all[i])
    assert_false(Bool(Kind.from_wire(0)))
    assert_false(Bool(Kind.from_wire(7)))
    assert_false(Bool(Kind.from_wire(-1)))
    assert_equal(Kind.probe().wire().number(), 5)
    assert_equal(Kind.repair().wire().number(), 6)
    assert_true(Kind.linux() == Kind.linux())
    assert_true(Kind.linux() != Kind.reboot())


def test_unknown_enum_name_in_kinds_is_refused() raises:
    _expect(
        _refusal(_json("run-1", LINUX, "MAINTENANCE_KIND_FUTURE")),
        ParamsError.unknown_kind(),
        "kinds holds a kind this hook does not know",
    )
    _expect(
        _refusal(_json("run-1", "MAINTENANCE_KIND_FUTURE")),
        ParamsError.unknown_kind(),
        "kinds holds a kind this hook does not know",
    )


def test_a_key_given_in_both_spellings_is_not_maintain() raises:
    _expect(
        _refusal('{"runId":"run-1","run_id":"run-2","kinds":["MAINTENANCE_KIND_LINUX"]}'),
        ParamsError.not_maintain(),
        NOT_MAINTAIN_TEXT,
    )
    _expect(
        _refusal('{"runId":"run-1","runId":"run-2","kinds":["MAINTENANCE_KIND_LINUX"]}'),
        ParamsError.not_maintain(),
        NOT_MAINTAIN_TEXT,
    )
    var proto_spelling = _read('{"run_id":"run-1","kinds":["MAINTENANCE_KIND_LINUX"],"linux_scope":"LINUX_SCOPE_SECURITY"}')
    assert_equal(proto_spelling.run_id(), "run-1")
    assert_equal(proto_spelling.maintain().linux_scope.number(), 1)


def test_integer_enum_values_and_u64_strings_are_read() raises:
    var params = _read(
        '{"runId":"run-1","action":1,"kinds":[3,4],"linuxScope":2,"drainDeadlineSecs":"600","macosPath":2,"returnSecs":"900","macosMajor":true}'
    )
    assert_equal(params.kinds(), kind_list(Kind.linux(), Kind.reboot()))
    var maintain = params.maintain()
    assert_equal(maintain.action.number(), 1)
    assert_equal(maintain.linux_scope.number(), 2)
    assert_equal(maintain.macos_path.number(), 2)
    assert_true(Bool(maintain.drain_deadline_secs))
    assert_equal(Int(maintain.drain_deadline_secs.value()), 600)
    assert_equal(Int(maintain.return_secs), 900)
    assert_true(maintain.macos_major)
    var stringly = _read('{"runId":"run-1","kinds":["3"]}')
    assert_equal(stringly.kinds(), kind_list(Kind.linux()))
    var absent = _read(_json("run-1", LINUX))
    assert_false(Bool(absent.maintain().drain_deadline_secs))
    assert_equal(Int(absent.maintain().return_secs), 0)
    assert_false(absent.maintain().macos_major)


def test_invalid_utf8_and_deep_nesting_are_not_maintain() raises:
    var bytes = _bytes_of('{"runId":"run-1","kinds":["MAINTENANCE_KIND_LINUX"],"x":"')
    bytes.append(UInt8(0xFF))
    for b in _bytes_of('"}'):
        bytes.append(b)
    var invalid: Optional[ParamsError] = None
    try:
        _ = MaintainParams.from_bytes(bytes)
    except e:
        invalid = Optional[ParamsError](e.copy())
    _expect(invalid, ParamsError.not_maintain(), NOT_MAINTAIN_TEXT)
    var deep = '{"runId":"run-1","kinds":["MAINTENANCE_KIND_LINUX"],"deep":' + _repeat("[", 200) + _repeat("]", 200) + "}"
    _expect(_refusal(deep), ParamsError.not_maintain(), NOT_MAINTAIN_TEXT)
    var shallow = '{"runId":"run-1","kinds":["MAINTENANCE_KIND_LINUX"],"deep":' + _repeat("[", 100) + _repeat("]", 100) + "}"
    assert_false(Bool(_refusal(shallow)))


def test_a_params_file_the_rust_daemon_wrote_is_read() raises:
    var params = MaintainParams.read(FileInput("fixtures/maintenance/hook/maintain_params.json"))
    assert_equal(params.run_id(), "run-7")
    assert_equal(params.kinds(), kind_list(Kind.linux(), Kind.reboot()))
    var maintain = params.maintain()
    assert_equal(maintain.action.number(), 1)
    assert_equal(maintain.linux_scope.number(), 2)
    assert_equal(maintain.macos_path.number(), 0)
    assert_true(Bool(maintain.drain_deadline_secs))
    assert_equal(Int(maintain.drain_deadline_secs.value()), 600)
    assert_equal(Int(maintain.return_secs), 900)
    assert_true(maintain.macos_major)
    assert_equal(len(maintain.xcodes), 0)
    assert_equal(len(maintain.xcode_remove), 0)
    assert_equal(maintain.xcode_default, "")


def test_the_file_read_is_bounded_and_names_what_failed() raises:
    var dir = scratch(test_tmpdir(), "mh-params-bounds")
    var big = join(dir, "big.json")
    with open(big, "w") as f:
        f.write(_repeat(" ", 70000))
    var too_large: Optional[ParamsError] = None
    try:
        _ = MaintainParams.read(FileInput(big))
    except e:
        too_large = Optional[ParamsError](e.copy())
    _expect(too_large, ParamsError.too_large(), "the parameters are more than 65536 bytes")
    var missing = join(dir, "missing.json")
    var absent: Optional[ParamsError] = None
    try:
        _ = MaintainParams.read(FileInput(missing))
    except e:
        absent = Optional[ParamsError](e.copy())
    _expect(
        absent,
        ParamsError.read(String(missing, ": No such file or directory (os error 2)")),
        String("the parameters could not be read: ", missing, ": No such file or directory (os error 2)"),
    )


def test_new_checks_the_order_and_keeps_what_it_is_given() raises:
    var given = maintain_of("run-1", [MaintenanceKind(4), MaintenanceKind(3)])
    given.linux_scope = LinuxScope(99)
    var params = MaintainParams.new(given^)
    assert_equal(params.kinds(), kind_list(Kind.linux(), Kind.reboot()))
    assert_equal(params.maintain().linux_scope.number(), 99)
    var copied = params.maintain()
    copied.run_id = "changed"
    assert_equal(params.run_id(), "run-1")
    assert_equal(params.maintain().kinds[0].number(), 4)
    # The run id is checked before the count, the count before the kinds, and the first wrong kind wins.
    var empty_id = maintain_of("", List[MaintenanceKind]())
    var refused_id: Optional[ParamsError] = None
    try:
        _ = MaintainParams.new(empty_id^)
    except e:
        refused_id = Optional[ParamsError](e.copy())
    _expect(refused_id, ParamsError.run_id(), "run_id is not 1 to 64 bytes")
    _expect(_refusal_of_new([99, 99]), ParamsError.unknown_kind(), "kinds holds a kind this hook does not know")
    _expect(_refusal_of_new([3, 3, 99]), ParamsError.duplicate_kind(Kind.linux()), "kinds holds linux twice")
    _expect(_refusal_of_new([99, 3, 3]), ParamsError.unknown_kind(), "kinds holds a kind this hook does not know")
    _expect(_refusal_of_new([]), ParamsError.kind_count(0), "kinds holds 0 entries, not 1 to 4")
    assert_equal(MAX_KINDS, 4)
    assert_equal(MAX_PARAMS_BYTES, 65536)
    assert_equal(String(MAINTAIN_MESSAGE), "hostkeeper.agent.v1.Maintain")


def test_maintain_of_leaves_every_other_field_at_its_default() raises:
    var made = maintain_of("run-9", [MaintenanceKind(1)])
    assert_equal(made.run_id, "run-9")
    assert_equal(made.action.number(), 0)
    assert_equal(len(made.kinds), 1)
    assert_equal(made.kinds[0].number(), 1)
    assert_equal(made.linux_scope.number(), 0)
    assert_false(Bool(made.drain_deadline_secs))
    assert_equal(made.macos_path.number(), 0)
    assert_equal(len(made.xcodes), 0)
    assert_equal(len(made.xcode_remove), 0)
    assert_equal(made.xcode_default, "")
    assert_equal(Int(made.return_secs), 0)
    assert_false(made.macos_major)


def test_the_error_texts_and_equality() raises:
    assert_equal(String(ParamsError.read("the pipe broke")), "the parameters could not be read: the pipe broke")
    assert_equal(String(ParamsError.too_large()), "the parameters are more than 65536 bytes")
    assert_equal(String(ParamsError.not_maintain()), NOT_MAINTAIN_TEXT)
    assert_equal(String(ParamsError.run_id()), "run_id is not 1 to 64 bytes")
    assert_equal(String(ParamsError.kind_count(7)), "kinds holds 7 entries, not 1 to 4")
    assert_equal(String(ParamsError.unknown_kind()), "kinds holds a kind this hook does not know")
    assert_equal(String(ParamsError.duplicate_kind(Kind.xcode())), "kinds holds xcode twice")
    assert_true(ParamsError.kind_count(1) == ParamsError.kind_count(1))
    assert_true(ParamsError.kind_count(1) != ParamsError.kind_count(2))
    assert_true(ParamsError.duplicate_kind(Kind.linux()) != ParamsError.duplicate_kind(Kind.xcode()))
    assert_true(ParamsError.read("a") != ParamsError.read("b"))
    assert_true(ParamsError.read("a") == ParamsError.read("a"))
    assert_true(ParamsError.too_large() != ParamsError.run_id())
    assert_true(ParamsError.not_maintain() != ParamsError.unknown_kind())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
