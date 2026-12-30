# =============================================================================
# test_verbs_prepare_params.mojo -- the params a manifest declares as the hook's params, the scalar each value is, and the refusal of
# an entry whose installer has no steps in this daemon.
# =============================================================================
#
# The port of the params rules of crates/hostkeeper-daemon/src/verbs/update.rs `declared_params` (the Rust `Params::parse_declared`
# of hostkeeper-hook, whose refusals this function repeats) beyond what test_orders_b.mojo's
# declared_params_refuse_what_a_params_file_may_not_hold proves (a reserved key, a table of scalars): the Rust crate's tests of
# `parse_declared` are in its own crate and are not ported here; these tests assert what `declared_params` answers, text by text.
#
# Deviations from the Rust, all of the shape of the language and of the code they test:
#   * `declared_params` is `params_of` over the table's sorted keys, and `_scalar` is `scalar_as` over the value's own kind: both are
#     public so that a test can give them what the table's own reader never gives (a key the table does not hold, a kind that is
#     not the value's).
#   * The text of a TOML error is the one komira's `toml` writes: each test builds the expected text from the same call, so it holds
#     whatever komira words it.
# Not ported: the refusal of an entry that names an installer with no steps is reachable by no order (the receipt check refuses an
# installer the daemon does not list first); it is tested through `native_or_refuse`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from toml import TomlKind, TomlValue, parse_toml

from hostkeeper_config import debug_str
from hostkeeper_hook import Params, Scalar

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.repository_verdict import Native, native_of_entry
from hostkeeper_daemon.testing_apt import apt_entry
from hostkeeper_daemon.verbs_prepare import declared_params, native_or_refuse, params_of, scalar_as


# The `Reply` that `declared_params` of the TOML text `text` is refused with; the test fails when it is let through.
def _refused(text: String) raises -> Reply:
    var table = parse_toml(text.as_bytes())
    try:
        _ = declared_params(table)
    except refused:
        return refused.copy()
    raise Error("the params were accepted: " + text)


def _mismatch(detail: String) -> Reply:
    return Reply.refused(Refusal.MANIFEST_MISMATCH, detail)


def _same(got: Reply, want: Reply) raises:
    assert_true(got.refusal() == want.refusal(), String(got))
    assert_equal(got.detail, want.detail)


# Proves a table of one scalar of each kind is the params it spells: `flag` is the boolean, `ratio` the float, `name` the text and
# `count` the integer. Catches a kind of scalar read as another or dropped.
def test_a_table_of_scalars_is_its_params() raises:
    var text = String('flag = true\nratio = 1.5\nname = "x"\ncount = 3\n')
    var table = parse_toml(text.as_bytes())
    var params = declared_params(table)
    assert_true(params.get("flag").value().as_bool() == Optional[Bool](True))
    assert_true(params.get("ratio").value().as_float() == Optional[Float64](1.5))
    assert_true(params.get("name").value().as_text() == Optional[String]("x"))
    assert_true(params.get("count").value().as_integer() == Optional[Int64](3))
    assert_false(Bool(params.get("absent")))


# Proves the keys are read in byte order whatever order the table spells them in: of two values that are not scalars, the key that
# sorts first is the one named in the refusal, `alpha` though `zeta` is written first; a table value is refused the same way.
# Catches keys read in the order written, which would name `zeta`.
def test_the_keys_are_read_in_byte_order_and_a_non_scalar_names_its_key() raises:
    var arrays = _refused("zeta = [1]\nalpha = [2]\n")
    _same(
        arrays,
        _mismatch("params key " + debug_str("alpha") + " is not a scalar (a dotted key must be quoted)"),
    )
    var tables = _refused("[nest]\ninner = 1\n")
    _same(
        tables,
        _mismatch("params key " + debug_str("nest") + " is not a scalar (a dotted key must be quoted)"),
    )


# Proves the two bounds of the reserved namespace must be whole non-negative numbers of seconds: a negative or a text
# `updater.promotion_ceiling_secs` and `updater.drain_deadline_unix` are refused with their own texts. Catches a bound that is
# negative or not a number passed to the hook.
def test_a_ceiling_and_a_deadline_must_be_whole_seconds() raises:
    var ceiling = String('"updater.promotion_ceiling_secs"')
    var negative = _refused(ceiling + " = -1\n")
    _same(negative, _mismatch("updater.promotion_ceiling_secs must be a whole number of seconds, not negative"))
    var text = _refused(ceiling + ' = "soon"\n')
    _same(text, _mismatch("updater.promotion_ceiling_secs must be a whole number of seconds, not negative"))
    var deadline = String('"updater.drain_deadline_unix"')
    var late = _refused(deadline + " = -5\n")
    _same(
        late,
        _mismatch("updater.drain_deadline_unix must be a whole number of seconds since the Unix epoch, not negative"),
    )
    var float_deadline = _refused(deadline + " = 1.5\n")
    _same(
        float_deadline,
        _mismatch("updater.drain_deadline_unix must be a whole number of seconds since the Unix epoch, not negative"),
    )


# Proves a bound that is a whole number passes those checks and is then refused only for living in the namespace the updater
# writes (`updater.`), with the key named, and that the flag `updater.after_force` must be a boolean: a text there is refused so.
# Catches a valid bound refused for the wrong reason, or an after-force flag that is no boolean accepted.
def test_a_valid_bound_is_refused_only_for_its_namespace_and_the_flag_must_be_boolean() raises:
    var ceiling = _refused('"updater.promotion_ceiling_secs" = 5\n')
    _same(
        ceiling,
        _mismatch(
            "params key "
            + debug_str("updater.promotion_ceiling_secs")
            + " is in the namespace `updater.`, which only the updater writes"
        ),
    )
    var deadline = _refused('"updater.drain_deadline_unix" = 0\n')
    _same(
        deadline,
        _mismatch(
            "params key "
            + debug_str("updater.drain_deadline_unix")
            + " is in the namespace `updater.`, which only the updater writes"
        ),
    )
    var flag = _refused('"updater.after_force" = "yes"\n')
    _same(flag, _mismatch("updater.after_force must be a boolean"))


# Proves each reserved key that holds text must be text: `updater.run_id` as an integer is refused naming the key. Catches a
# reserved text key of another kind handed to the hook.
def test_a_reserved_text_key_must_be_text() raises:
    var reply = _refused('"updater.run_id" = 3\n')
    _same(reply, _mismatch("reserved key " + debug_str("updater.run_id") + " must be text"))


# Proves what the hook's own validation refuses is refused with its own text: a `updater.previous_release` with no
# `updater.previous_version` (a first install has neither, an update both). Catches a params table the hook would refuse at its
# run reaching the runner.
def test_the_hooks_own_validation_is_refused_with_its_text() raises:
    var reply = _refused('"updater.previous_release" = "/a"\n')
    var reference = Params()
    reference.insert("updater.previous_release", Scalar.text("/a"))
    var wanted = String()
    try:
        reference.validate()
    except invalid:
        wanted = String(invalid)
    assert_true(wanted.byte_length() > 0, "the reference params are valid")
    _same(reply, _mismatch(wanted))


# Proves a value that is not a table is refused with the table reader's own text (`the params file is not a TOML table: ...`), and
# so is a key the table does not hold. Catches a params file that is no table read as empty.
def test_a_value_that_is_no_table_and_a_key_it_lacks_are_refused() raises:
    var not_table = TomlValue(string="x")
    var keys_text = String()
    try:
        _ = not_table.keys()
    except e:
        keys_text = String(e)
    var refused = Optional[Reply]()
    try:
        _ = declared_params(not_table)
    except bad:
        refused = Optional[Reply](bad.copy())
    assert_true(Bool(refused), "a string is no params table")
    _same(refused.value(), _mismatch("the params file is not a TOML table: " + keys_text))

    var held = parse_toml(String("present = 1\n").as_bytes())
    var missing_text = String()
    try:
        _ = held.get("absent")
    except e:
        missing_text = String(e)
    var keys = List[String]()
    keys.append("absent")
    var lacking = Optional[Reply]()
    try:
        _ = params_of(held, keys)
    except bad:
        lacking = Optional[Reply](bad.copy())
    assert_true(Bool(lacking), "a key the table lacks is refused")
    _same(lacking.value(), _mismatch("the params file is not a TOML table: " + missing_text))


# Proves a value read as a kind it is not is refused with the reader's own text: a string read as a boolean. Catches a value whose
# accessor fails taken as a scalar.
def test_a_value_read_as_the_wrong_kind_is_refused() raises:
    var value = TomlValue(string="x")
    var wanted = String()
    try:
        _ = value.as_bool()
    except e:
        wanted = String(e)
    var refused = Optional[Reply]()
    try:
        _ = scalar_as("k", TomlKind.BOOLEAN, value)
    except bad:
        refused = Optional[Reply](bad.copy())
    assert_true(Bool(refused), "a string is no boolean")
    _same(refused.value(), _mismatch(wanted))
    var same = scalar_as("k", TomlKind.STRING, value)
    assert_true(same.as_text() == Optional[String]("x"))


# Proves an entry whose installer has no steps in this daemon is refused `order_invalid` naming the installer, and that an apt
# entry gets its repository installer. Catches an entry staged with no installer to run.
def test_an_entry_whose_installer_has_no_steps_is_order_invalid() raises:
    var entry = apt_entry("1.0.0-1", "ab")
    var native = native_or_refuse(native_of_entry(entry), entry)
    assert_true(native.kind == Native.REPOSITORY)
    entry.installer = "hostkeeper-archive"
    var refused = Optional[Reply]()
    try:
        _ = native_or_refuse(native_of_entry(entry), entry)
    except bad:
        refused = Optional[Reply](bad.copy())
    assert_true(Bool(refused), "an installer with no steps is refused")
    _same(
        refused.value(),
        Reply.refused(
            Refusal.ORDER_INVALID,
            "the installer " + debug_str("hostkeeper-archive") + " of the entry has no steps in this daemon",
        ),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
