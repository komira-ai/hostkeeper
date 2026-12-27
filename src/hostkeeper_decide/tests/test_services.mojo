# =============================================================================
# test_services.mojo -- the rollout file: what `Services.parse` reads and the words of each refusal.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/services_tests.rs, services_repository_tests.rs and the selector
# refusals of membership_tests.rs (the tests that run `Services::parse`; the ones that read a file from disk or run the
# decision across two services are not pure parsing and are in the other files of this package). The words of a
# refusal that serde makes (`unknown field`, `invalid type`, `missing field`, `invalid value`) are serde's; the Rust
# `toml` crate puts a frame around them (`TOML parse error at line L, column C`, the source line and a caret), which
# the Mojo reader does not, so a `ServicesError.PARSE` text here is the Rust one without that frame. Two texts
# differ from Rust's in their words, and the tests that reach them say so and pin what both share: a value that is a
# date where a string is wanted (Rust names it a map) and a rollback that is not a string (Rust says `wanted string or
# table`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.consts import MAX_COUNT
from hostkeeper_decide.plan import Advance
from hostkeeper_decide.services import ServiceDef, Services, ServicesError
from hostkeeper_decide.settings import DeferBackoff, FailThreshold, Rollback, VersionScheme

def _service_keys() -> String:
    """serde's list of the fields of a `[[service]]` table (services.rs `RawService`)."""
    return (
        String("one of `name`, `version_scheme`, `roles`, `priority`, `selector`, `install_when_absent`, `bake_beats`,")
        + " `canary`, `stages`, `rollback`, `rollback_after_failed`, `min_version`, `defer_backoff`, `repository`"
    )


def _a_stage() -> String:
    """What `Plan::read` says of a stage that is neither a percent nor a table of one (stages.rs:173)."""
    return String('a stage is a percent, 10, or a table, { percent = 10, advance = "auto" } or "manual"')


def _with(extra: String) -> String:
    """A definition of the service `a` on `daemon` with `extra` lines after its keys."""
    return String('[[service]]\nname = "a"\nroles = ["daemon"]\n') + extra + "\n"


def _refusal(text: String) raises -> ServicesError:
    """Why `Services.parse` refuses `text`; raises when it accepts it."""
    try:
        _ = Services.parse(text)
    except e:
        return e.copy()
    raise Error("accepted: " + text)


def _parse_refused(text: String, said: String) raises:
    """`text` is refused as not of the shape (`ServicesError.PARSE`) with `services: ` and `said`."""
    var e = _refusal(text)
    assert_equal(e.kind, ServicesError.PARSE, text)
    assert_equal(String(e), String("services: ") + said, text)


def _invalid(text: String, said: String) raises:
    """`text` is refused as unusable (`ServicesError.INVALID`) with `services: ` and `said`."""
    var e = _refusal(text)
    assert_equal(e.kind, ServicesError.INVALID, text)
    assert_equal(String(e), String("services: ") + said, text)


def _def_of(text: String, name: String) raises -> ServiceDef:
    var found = Services.parse(text).get(name)
    if not found:
        raise Error("no service " + name)
    return found.take()


def _joined(items: List[String]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def _rep(piece: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += piece
    return out^


# services_tests.rs: `refusal(text)` is `to_string()` of the error; `read {0}` and `services: {0}` are the `#[error]`
# texts (services.rs:207-216).
def test_a_refusal_prints_as_rust_prints_it() raises:
    """Proves: a read refusal prints `read ` and its text, a parse or an unusable value prints `services: ` and its
    text, and two refusals are equal when kind and text are. Catches a refusal printed with the other kind's prefix."""
    var read = ServicesError(ServicesError.READ, "/x/rollout.toml: it is over 1048576 bytes")
    assert_equal(String(read), "read /x/rollout.toml: it is over 1048576 bytes")
    var parse = ServicesError(ServicesError.PARSE, "unknown field `x`")
    assert_equal(String(parse), "services: unknown field `x`")
    var invalid = ServicesError(ServicesError.INVALID, "a has no roles")
    assert_equal(String(invalid), "services: a has no roles")
    assert_true(parse == ServicesError(ServicesError.PARSE, "unknown field `x`"))
    assert_true(parse != ServicesError(ServicesError.INVALID, "unknown field `x`"))
    assert_true(parse != ServicesError(ServicesError.PARSE, "unknown field `y`"))


# services.rs:204 derives `PartialEq` over the map of definitions.
def test_services_are_equal_when_they_define_the_same_definitions() raises:
    """Proves: two parses of one file are equal, and files that differ in how many services, in a name or in one
    setting of a definition are not. Catches an equality that ignores the names or the settings."""
    var one = Services.parse(_with(""))
    assert_true(one == Services.parse(_with("")))
    assert_false(one != Services.parse(_with("")))
    var two = Services.parse(_with("") + _with("").replace('name = "a"', 'name = "b"'))
    assert_true(one != two)
    assert_true(two != one)
    assert_true(one != Services.parse(_with("").replace('name = "a"', 'name = "b"')))
    assert_true(one != Services.parse(_with("priority = 3")))
    assert_true(Services() == Services.parse(""))


# services_tests.rs `a_rollout_file_that_cannot_work_is_refused`: `service = 3` and a file that is not TOML.
def test_text_that_is_not_toml_is_refused_as_a_parse_error() raises:
    """Proves: a file that is not TOML is refused as `PARSE` at the line that broke it, with the reader's own words
    after `services: line L, column C: `. Catches a file that is not TOML read as an empty one."""
    var e = _refusal("service = ")
    assert_equal(e.kind, ServicesError.PARSE)
    assert_true(String(e).startswith("services: line 1, column "))
    var late = _refusal("[[service]]\nname = \"a\"\nroles = [\n")
    assert_equal(late.kind, ServicesError.PARSE)
    assert_true(String(late).startswith("services: line "))


# services_tests.rs `a_rollout_file_defines_at_most_the_most_services`: 16 are defined, 17 are refused.
def test_a_rollout_file_defines_at_most_sixteen_services() raises:
    """Proves: a file of exactly 16 services is read and one of 17 is refused with `more than 16 services`. Catches no
    cap on the services of a file, or a cap off by one."""
    var sixteen = String()
    for i in range(16):
        sixteen += '[[service]]\nname = "svc-' + String(i) + '"\nroles = ["daemon"]\n'
    assert_equal(len(Services.parse(sixteen)), 16)
    _invalid(sixteen + '[[service]]\nname = "svc-16"\nroles = ["daemon"]\n', "more than 16 services")


# services_tests.rs `a_rollout_file_that_cannot_work_is_refused`: `service = 3`, and the type words of serde that
# `toml` gives a value (services.rs:221, `RawFile`).
def test_a_service_key_that_is_no_array_is_refused_with_the_type_it_is() raises:
    """Proves: `service` of another type than an array of tables is refused naming the type serde names it by: an
    integer, a string with its quotes, a float, and a boolean. Catches a wrong type read as no services."""
    _parse_refused("service = 3\n", "invalid type: integer `3`, expected a sequence")
    _parse_refused('service = "x"\n', 'invalid type: string "x", expected a sequence')
    _parse_refused("service = 1.5\n", "invalid type: floating point `1.5`, expected a sequence")
    _parse_refused("service = true\n", "invalid type: boolean `true`, expected a sequence")
    _parse_refused("service = false\n", "invalid type: boolean `false`, expected a sequence")
    _parse_refused("service = [1]\n", "invalid type: integer `1`, expected struct RawService")


def test_a_name_of_the_wrong_type_is_refused_with_the_type_it_is() raises:
    """Proves: a `name` that is an array, a table or a string is named as serde says (`sequence`, `map`). A date is
    named `map`, as the `toml` crate gives serde a date. Catches a value of another type taken as a name."""
    var head = String("[[service]]\n")
    _parse_refused(head + 'name = ["a"]\n', "invalid type: sequence, expected a string")
    _parse_refused(head + 'name = { a = 1 }\n', "invalid type: map, expected a string")
    _parse_refused(head + "name = 5\n", "invalid type: integer `5`, expected a string")
    _parse_refused(head + "name = true\n", "invalid type: boolean `true`, expected a string")
    _parse_refused(head + "name = 1.5\n", "invalid type: floating point `1.5`, expected a string")
    _parse_refused(head + "name = 1979-05-27\n", "invalid type: map, expected a string")


# services_tests.rs `each_removed_key_is_refused_by_name`: the keys of an earlier build, then the table form of roles
# with the text that says what to write.
def test_each_removed_key_is_refused_by_name() raises:
    """Proves: a key an earlier build read (`after`, `require_min_up`, `max_updating`, `min_up`, `never_last`) is
    refused as `PARSE` with serde's text naming it and the fields the table has. Catches a removed key silently
    dropped, which would leave an operator believing a limit still holds."""
    var keys: List[String] = ["after", "require_min_up", "max_updating", "min_up", "never_last"]
    for i in range(len(keys)):
        _parse_refused(_with(keys[i] + " = 1"), "unknown field `" + keys[i] + "`, expected " + _service_keys())


def test_the_table_form_of_roles_is_refused_with_the_text_that_says_what_to_write() raises:
    """Proves: `[service.roles.<name>]` tables, with each key an earlier build read in them, are refused as `INVALID`
    with the whole text that says to write `roles = ["daemon"]` and names the type `table`. Catches a table of roles
    read as a list, or refused with a text that does not say what to write."""
    var said = (
        "a: roles must be a list of role names, roles = [\"daemon\"], not a value of type table; the"
        " [service.roles.<name>] tables, with their max_updating, min_up, never_last and after keys, are no longer read"
    )
    var keys: List[String] = ["max_updating", "min_up", "never_last", "after"]
    for i in range(len(keys)):
        _invalid('[[service]]\nname = "a"\n[service.roles.daemon]\n' + keys[i] + " = 1\n", said)
    _invalid('[[service]]\nname = "a"\n[service.roles.daemon]\n', said)


# services_tests.rs `roles_are_a_list_of_role_names`: each other value is refused with the type it was.
def test_roles_that_are_not_a_list_of_names_are_refused_with_their_type() raises:
    """Proves: a `roles` that is a string, an integer, a float, a boolean, a mixed array, a table or a date is refused
    as `INVALID` with the text that names its type (`string`, `integer`, `float`, `boolean`, `array`, `table`,
    `datetime`). Catches a value of one type read as the roles of another."""
    var head = String('[[service]]\nname = "a"\n')
    var kinds: List[String] = ["string", "integer", "float", "boolean", "array", "table", "datetime"]
    var values: List[String] = [
        'roles = "daemon"',
        "roles = 5",
        "roles = 1.5",
        "roles = true",
        'roles = ["daemon", 3]',
        "roles = { daemon = 1 }",
        "roles = 1979-05-27",
    ]
    for i in range(len(kinds)):
        _invalid(
            head + values[i] + "\n",
            "a: roles must be a list of role names, roles = [\"daemon\"], not a value of type "
            + kinds[i]
            + "; the [service.roles.<name>] tables, with their max_updating, min_up, never_last and after keys,"
            " are no longer read",
        )


def test_a_service_with_no_roles_is_refused_and_roles_come_in_the_formats_order() raises:
    """Proves: an empty list and a missing key are both `a has no roles`, and the roles of a definition come back as
    the desired-state format orders them (frontend, storage, daemon, mac-daemon) and by name after. Catches a role
    order that follows the file."""
    _invalid('[[service]]\nname = "a"\nroles = []\n', "a has no roles")
    _invalid('[[service]]\nname = "a"\n', "a has no roles")
    var storage_first = _def_of('[[service]]\nname = "a"\nroles = ["storage", "daemon"]\n', "a")
    assert_equal(_joined(storage_first.role_names()), "storage,daemon")
    var mixed = _def_of('[[service]]\nname = "a"\nroles = ["zeta", "alpha", "daemon", "frontend"]\n', "a")
    assert_equal(_joined(mixed.role_names()), "frontend,daemon,alpha,zeta")


def test_a_role_is_any_role_name_listed_once() raises:
    """Proves: a role that is no role name is refused naming it, a role listed twice is refused naming it, and any
    well-formed name (`cook`, `cache`) is a role. Catches a closed list of roles, or a repeat taken for one role."""
    _invalid(_with("").replace('"daemon"', '"Cook"'), "Cook is not a role name")
    _invalid(_with("").replace('"daemon"', '"a--b"'), "a--b is not a role name")
    _invalid(_with("").replace('"daemon"', '"daemon", "daemon"'), "a: roles lists daemon twice")
    var opened = _def_of(_with("").replace('"daemon"', '"cook", "cache"'), "a")
    assert_equal(_joined(opened.roles.keys()), "cache,cook")


# services_tests.rs `a_rollout_file_that_cannot_work_is_refused`: the bad names, kbf is no reserved name, the repeat.
def test_a_service_name_is_checked_and_defined_once() raises:
    """Proves: an empty name, an upper-case one and one with a space are refused with the name quoted as Rust's `{:?}`
    writes it, a name repeated is refused, and `kbf` is a name like another, anywhere in the file. Catches a name the
    wire would refuse being accepted, or a reserved name."""
    var role = String('roles = ["daemon"]\n')
    var tail = ' is not 1 to 64 bytes of lowercase letters, digits and -'
    _invalid('[[service]]\nname = ""\n' + role, 'service name ""' + tail)
    _invalid('[[service]]\nname = "Upper"\n' + role, 'service name "Upper"' + tail)
    _invalid('[[service]]\nname = "has space"\n' + role, 'service name "has space"' + tail)
    var kbf_later = _with("") + _with("").replace('name = "a"', 'name = "kbf"')
    assert_equal(len(Services.parse(kbf_later)), 2)
    _invalid(_with("") + _with(""), "a is defined twice")
    assert_equal(Services.parse(_with("").replace('name = "a"', 'name = "js-server2"')).names()[0], "js-server2")
    assert_equal(Services.parse(_with("").replace('name = "a"', 'name = "web-2"')).names()[0], "web-2")


# services_tests.rs `a_service_name_has_the_wires_length_cap`.
def test_a_service_name_has_the_wires_length_cap() raises:
    """Proves: a name of 64 bytes is defined and one of 65 is refused with `64 bytes` in the text. Catches the file's
    name check drifting from the wire's."""
    var at_cap = _rep("a", 64)
    assert_true(Services.parse(_with("").replace('name = "a"', 'name = "' + at_cap + '"')).has(at_cap))
    var over = _refusal(_with("").replace('name = "a"', 'name = "' + at_cap + 'a"'))
    assert_equal(over.kind, ServicesError.INVALID)
    assert_true("64 bytes" in over.text)


# services_tests.rs `install_when_absent_true_is_refused_and_false_still_reads`.
def test_install_when_absent_true_is_refused_and_false_still_reads() raises:
    """Proves: `install_when_absent = true` is refused with the whole text that names what replaced it, `false` reads
    and changes nothing, and a value that is no boolean is refused as serde says. Catches the key silently ignored."""
    _invalid(
        _with("install_when_absent = true"),
        "a: install_when_absent = true is no longer read: a host the service is assigned to that does not run it is"
        " ordered to install it; take the key out",
    )
    var read = Services.parse(_with("install_when_absent = false"))
    assert_equal(_joined(read.names()), "a")
    assert_true(read == Services.parse(_with("")))
    _parse_refused(_with('install_when_absent = "yes"'), 'invalid type: string "yes", expected a boolean')


# services_tests.rs `version_scheme_defaults_to_semver_and_any_other_value_is_refused`.
def test_version_scheme_defaults_to_semver_and_any_other_value_is_refused() raises:
    """Proves: `version_scheme` is optional, `semver` is its default and its only value, any other word is refused
    quoting it, and a value that is no string is a parse refusal. Catches a scheme the coordinator cannot order
    versions by being accepted."""
    var named = Services.parse(_with('version_scheme = "semver"'))
    assert_true(named == Services.parse(_with("")))
    assert_true(named.get("a").value().version_scheme == VersionScheme.SEMVER)
    _invalid(
        _with('version_scheme = "calver"'),
        'a: version_scheme is "calver", and "semver" is the only scheme',
    )
    _invalid(_with('version_scheme = ""'), 'a: version_scheme is "", and "semver" is the only scheme')
    # The Rust text frames this with the source line, which names `version_scheme`; the Mojo text has no frame.
    _parse_refused(_with("version_scheme = 2"), "invalid type: integer `2`, expected a string")


def test_priority_is_a_signed_32_bit_number() raises:
    """Proves: `priority` reads from -2147483648 to 2147483647 and a number outside, or a value of another type, is
    refused as serde says an `i32`. Catches a priority that wraps."""
    assert_equal(_def_of(_with("priority = 2147483647"), "a").priority, 2147483647)
    assert_equal(_def_of(_with("priority = -2147483648"), "a").priority, -2147483648)
    _parse_refused(_with("priority = 2147483648"), "invalid value: integer `2147483648`, expected i32")
    _parse_refused(_with("priority = -2147483649"), "invalid value: integer `-2147483649`, expected i32")
    _parse_refused(_with('priority = "high"'), 'invalid type: string "high", expected i32')


def test_a_count_is_an_unsigned_number_of_the_width_it_names() raises:
    """Proves: `bake_beats`, a threshold and a backoff are read as `u32` or `u64` and a negative number, a number
    past `u32` and another type are each refused as serde says. Catches a count that wraps or a text read as 0."""
    assert_equal(_def_of(_with("bake_beats = 100"), "a").bake_beats, 100)
    _parse_refused(_with("bake_beats = -1"), "invalid value: integer `-1`, expected u32")
    _parse_refused(_with("bake_beats = 4294967296"), "invalid value: integer `4294967296`, expected u32")
    _parse_refused(_with('bake_beats = "x"'), 'invalid type: string "x", expected u32')
    _parse_refused(_with("defer_backoff = { initial_secs = -1 }"), "invalid value: integer `-1`, expected u64")
    _parse_refused(_with('defer_backoff = { max_secs = "x" }'), 'invalid type: string "x", expected u64')
    _parse_refused(
        _with("defer_backoff = { factor = 4294967296 }"), "invalid value: integer `4294967296`, expected u32"
    )
    _parse_refused(_with("rollback_after_failed = { percent = -1 }"), "invalid value: integer `-1`, expected u32")
    _parse_refused(_with("canary = { count = -1 }"), "invalid value: integer `-1`, expected u32")


def test_a_table_key_of_another_type_is_refused_by_the_struct_it_wanted() raises:
    """Proves: a `selector`, `canary`, `rollback_after_failed` or `defer_backoff` that is not a table is refused with
    `expected struct` and the Rust name of the type. Catches a scalar read as a table of defaults."""
    _parse_refused(_with("selector = 5"), "invalid type: integer `5`, expected struct RawSelector")
    _parse_refused(_with("canary = 5"), "invalid type: integer `5`, expected struct RawCanary")
    _parse_refused(_with("rollback_after_failed = 5"), "invalid type: integer `5`, expected struct FailThreshold")
    _parse_refused(_with('defer_backoff = "x"'), 'invalid type: string "x", expected struct DeferBackoff')


# services.rs:228-247 (`RawService`), :263 (`RawCanary`), and membership.rs:60 (`RawSelector`), `FailThreshold` of
# reconcile.rs and `DeferBackoff` of defer.rs: each table has `deny_unknown_fields`, and serde lists what it knows.
def test_every_table_refuses_a_key_it_does_not_know_naming_what_it_knows() raises:
    """Proves: an unknown key is refused naming it and the fields of the table it is in: one name (`service`, `count`),
    two (`roles` or `labels`, `percent` or `min_hosts`) or more (`initial_secs`, `factor`, `max_secs`). Catches a key
    this build does not read being ignored."""
    _parse_refused('ci_services = ["kbf"]\n' + _with(""), "unknown field `ci_services`, expected `service`")
    _parse_refused("[[service]]\nname = \"a\"\nbogus = 1\n", "unknown field `bogus`, expected " + _service_keys())
    _parse_refused(_with("canary = { roles = [\"daemon\"] }"), "unknown field `roles`, expected `count`")
    _parse_refused(_with("[service.selector]\nhosts = []"), "unknown field `hosts`, expected `roles` or `labels`")
    _parse_refused(
        _with("rollback_after_failed = { bogus = 1 }"), "unknown field `bogus`, expected `percent` or `min_hosts`"
    )
    _parse_refused(
        _with("defer_backoff = { bogus = 1 }"),
        "unknown field `bogus`, expected one of `initial_secs`, `factor`, `max_secs`",
    )


def test_a_missing_name_and_a_canary_without_a_count_are_named() raises:
    """Proves: a `[[service]]` with no `name` is refused with `missing field `name`` and a `canary = {}` with
    `missing field `count``. Catches a nameless service or a canary of no hosts read with a default."""
    _parse_refused('[[service]]\nroles = ["daemon"]\n', "missing field `name`")
    _parse_refused(_with("canary = {}"), "missing field `count`")


def test_the_selector_is_read_and_refused_with_the_name_of_its_service() raises:
    """Proves: a selector keeps its roles and labels, one that names a role the service lacks or labels outside the
    grammar is refused as `INVALID` after the service name and `selector`, and a wrong type in it is refused as serde
    says. Catches a selector that names a role the service lacks, or a bad label, being accepted."""
    var head = String('[[service]]\nname = "other"\nroles = ["daemon"]\n[service.selector]\n')
    var good = _def_of(head + 'roles = ["daemon"]\nlabels = { zone = "a" }\n', "other")
    assert_true(Bool(good.selector))
    assert_equal(_joined(good.selector.value().roles.keys()), "daemon")
    assert_equal(good.selector.value().labels.get("zone").value(), "a")
    var lacking = "other: selector names storage, a role it does not have"
    _invalid(head + 'roles = ["storage"]\n', lacking)
    _invalid(head + 'roles = ["nonsense"]\n', "other: selector names nonsense, a role it does not have")
    var bad = "other: selector has a bad label: at most 8, each key and value 1 to 32 bytes of [a-z0-9-]"
    _invalid(head + 'labels = { Zone = "a" }\n', bad)
    _invalid(head + 'labels = { zone = "' + _rep("a", 33) + '" }\n', bad)
    var nine = String()
    for i in range(9):
        if i > 0:
            nine += ", "
        nine += "k" + String(i) + ' = "v"'
    _invalid(head + "labels = { " + nine + " }\n", bad)
    _parse_refused(head + 'roles = "daemon"\n', 'invalid type: string "daemon", expected a sequence')
    _parse_refused(head + "roles = [1]\n", "invalid type: integer `1`, expected a string")
    _parse_refused(head + "labels = 5\n", "invalid type: integer `5`, expected a map")
    _parse_refused(head + "labels = { zone = 5 }\n", "invalid type: integer `5`, expected a string")


def test_a_canary_is_one_to_ten_thousand_hosts() raises:
    """Proves: a canary reads its count and the plan has it as its first stage, and 0 and 10001 are refused with the
    bounds named. Catches a canary of no hosts or past the cap."""
    var canary = _def_of(_with("canary = { count = 2 }"), "a")
    assert_equal(canary.canary.value().count, 2)
    assert_false(canary.plan.defs()[0].share.is_percent)
    assert_equal(canary.plan.defs()[0].share.value, 2)
    _invalid(_with("canary = { count = 0 }"), "a: canary count is not 1 to 10000")
    _invalid(_with("canary = { count = 10001 }"), "a: canary count is not 1 to " + String(MAX_COUNT))


# stages.rs:123-135 (`RawStage`: a percent, a table of `percent` and `advance`, or anything else) and :172 (the text).
def test_a_stage_that_is_neither_a_percent_nor_a_table_of_one_is_refused() raises:
    """Proves: a stage that is a string, a float, a negative or a too large percent, a table whose percent or advance
    has another type or word, a table with a key it does not know, or a table with no percent is refused as `INVALID`
    with the one text that says what a stage is. Catches such a stage skipped or read as a percent."""
    var said = "a: " + _a_stage()
    _invalid(_with('stages = ["half"]'), said)
    _invalid(_with("stages = [1.5]"), said)
    _invalid(_with("stages = [-1]"), said)
    _invalid(_with("stages = [4294967296]"), said)
    _invalid(_with('stages = [{ percent = "x" }]'), said)
    _invalid(_with("stages = [{ percent = -1 }]"), said)
    _invalid(_with("stages = [{ percent = 4294967296 }]"), said)
    _invalid(_with("stages = [{ percent = 50, advance = 1 }]"), said)
    _invalid(_with('stages = [{ percent = 50, advance = "sometimes" }]'), said)
    _invalid(_with("stages = [{ percent = 50, bogus = 1 }]"), said)
    _invalid(_with('stages = [{ advance = "manual" }]'), said)
    _invalid(_with("stages = [10, 50, 100, [1]]"), said)


def test_a_stage_table_reads_its_percent_and_how_it_is_entered() raises:
    """Proves: a table stage reads `percent` and `advance` in either order, `auto` is the default and `manual` is
    kept, and a bare percent is entered by itself. Catches a manual stage entered by itself."""
    var plan = _def_of(
        _with(
            'stages = [10, { advance = "manual", percent = 50 }, { percent = 90, advance = "auto" }, { percent = 100 }]'
        ),
        "a",
    ).plan.defs()
    assert_equal(len(plan), 4)
    var percents: List[Int] = [10, 50, 90, 100]
    for i in range(4):
        assert_true(plan[i].share.is_percent)
        assert_equal(plan[i].share.value, percents[i])
        assert_true(plan[i].advance == (Advance.MANUAL if i == 1 else Advance.AUTO))


def test_rollback_is_manual_or_automatic() raises:
    """Proves: `rollback` reads `manual` and `automatic`, defaults to manual, and another word is refused naming the
    two. It is read as the `toml` crate reads an enum: a table of one entry names the variant by its key, and every
    other shape is refused with that crate's text. Catches an unknown word read as the default, and a table read
    another way than Rust reads it."""
    assert_true(_def_of(_with(""), "a").rollback == Rollback.MANUAL)
    assert_true(_def_of(_with('rollback = "manual"'), "a").rollback == Rollback.MANUAL)
    assert_true(_def_of(_with('rollback = "automatic"'), "a").rollback == Rollback.AUTOMATIC)
    _parse_refused(_with('rollback = "sometimes"'), "unknown variant `sometimes`, expected `manual` or `automatic`")
    _parse_refused(_with("rollback = 5"), "wanted string or table")
    _parse_refused(_with('rollback = "sometimes"'), "unknown variant `sometimes`, expected `manual` or `automatic`")
    assert_true(_def_of(_with("rollback = { automatic = {} }"), "a").rollback == Rollback.AUTOMATIC)
    assert_true(_def_of(_with("rollback = { manual = [] }"), "a").rollback == Rollback.MANUAL)
    _parse_refused(_with("rollback = {}"), "wanted exactly 1 element, found 0 elements")
    _parse_refused(_with("rollback = { manual = {}, automatic = {} }"), "wanted exactly 1 element, more than 1 element")
    _parse_refused(_with("rollback = { sometimes = {} }"), "unknown variant `sometimes`, expected `manual` or `automatic`")
    _parse_refused(_with("rollback = { manual = [1] }"), "expected empty array")
    _parse_refused(_with("rollback = { manual = { a = 1 } }"), "expected empty table")
    _parse_refused(_with("rollback = { manual = 1 }"), "expected table, found integer")


def test_min_version_is_a_version() raises:
    """Proves: `min_version` reads a version, a text that is none is refused as a parse refusal with the version's own
    words, and another type is refused as serde says. Catches a minimum that is not a version being accepted."""
    var svc = _def_of(_with('min_version = "0.0.18"'), "a")
    assert_equal(svc.min_version.value().as_str(), "0.0.18")
    assert_false(Bool(_def_of(_with(""), "a").min_version))
    _parse_refused(_with('min_version = "x"'), "the version must start with a digit")
    _parse_refused(_with('min_version = ""'), "the version is empty")
    _parse_refused(_with('min_version = "1:2"'), "the version has a character outside letters, digits and . + ~ -")
    _parse_refused(_with("min_version = 5"), "invalid type: integer `5`, expected a string")


def test_a_backoff_is_read_and_refused_with_its_reason() raises:
    """Proves: a `defer_backoff` is read key by key over the defaults and one that cannot be used is refused after the
    service name with the reason `check` gives. Catches a backoff of zero, a factor out of range or a cap under the
    first wait being accepted."""
    var read = _def_of(_with("defer_backoff = { initial_secs = 10, factor = 3, max_secs = 100 }"), "a")
    assert_true(read.defer_backoff == DeferBackoff(10, 3, 100))
    assert_true(_def_of(_with("defer_backoff = { factor = 4 }"), "a").defer_backoff == DeferBackoff(300, 4, 3600))
    assert_true(_def_of(_with(""), "a").defer_backoff == DeferBackoff.default())
    var head = "a: defer_backoff: "
    _invalid(_with("defer_backoff = { initial_secs = 0 }"), head + "initial_secs is 0")
    _invalid(_with("defer_backoff = { factor = 0 }"), head + "factor is not 1 to 16")
    _invalid(_with("defer_backoff = { factor = 17 }"), head + "factor is not 1 to 16")
    _invalid(_with("defer_backoff = { max_secs = 299 }"), head + "max_secs is under initial_secs")
    _invalid(_with("defer_backoff = { max_secs = 604801 }"), head + "max_secs is over 604800")


def test_the_rollback_threshold_is_read_and_bounded() raises:
    """Proves: `rollback_after_failed` reads over its defaults, a percent outside 1 to 100 and a minimum outside 1 to
    10000 are refused after the service name. Catches a threshold that can never or always trip."""
    var read = _def_of(_with("rollback_after_failed = { percent = 100, min_hosts = 10000 }"), "a")
    assert_true(read.rollback_after_failed == FailThreshold(100, 10000))
    var one_host = _def_of(_with("rollback_after_failed = { min_hosts = 1 }"), "a")
    assert_true(one_host.rollback_after_failed == FailThreshold(25, 1))
    var percent = "a: rollback_after_failed percent is not 1 to 100"
    _invalid(_with("rollback_after_failed = { percent = 0 }"), percent)
    _invalid(_with("rollback_after_failed = { percent = 101 }"), percent)
    var hosts = "a: rollback_after_failed min_hosts is not 1 to 10000"
    _invalid(_with("rollback_after_failed = { min_hosts = 0 }"), hosts)
    _invalid(_with("rollback_after_failed = { min_hosts = 10001 }"), hosts)


# services_repository_tests.rs: `a_service_names_komira_unless_its_table_says_another` and
# `a_repository_that_is_no_repository_name_is_refused`.
def test_a_service_names_komira_unless_its_table_says_another() raises:
    """Proves: a service that names no repository names `komira`, one that names one names it, and names of 1 and of
    32 bytes of `[a-z0-9-]` are taken. Catches a default other than `komira`, or a key read and dropped."""
    assert_equal(_def_of(_with(""), "a").repository, "komira")
    assert_equal(_def_of(_with('repository = "other-1"'), "a").repository, "other-1")
    assert_equal(_def_of(_with('repository = "a"'), "a").repository, "a")
    assert_equal(_def_of(_with('repository = "' + _rep("a", 32) + '"'), "a").repository, _rep("a", 32))


def test_a_repository_that_is_no_repository_name_is_refused() raises:
    """Proves: a `repository` that is empty, 33 bytes, upper case, holds a dot or a space is refused by words that name
    the service and quote the value, and one that is not text is a parse refusal. Catches a repository the registry
    could never hold."""
    var tail = " is not 1 to 32 bytes of lowercase letters, digits and -"
    var names: List[String] = ["", _rep("a", 33), "Komira", "a.b", "a b"]
    for i in range(len(names)):
        _invalid(_with('repository = "' + names[i] + '"'), 'a: repository "' + names[i] + '"' + tail)
    _parse_refused(_with("repository = 5"), "invalid type: integer `5`, expected a string")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
