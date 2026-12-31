# =============================================================================
# test_allow_list.mojo -- the one-entry allow-list: its required values, its defaults and what it refuses.
# =============================================================================
#
# The port of the config tests of crates/hostkeeper-oidc/src/tests.rs and tests_edges.rs. Each refusal asserts the
# error's `kind` and its whole text by equality (the Rust tests asserted `is_err` or a fragment); a key the table
# does not have, or a value of the wrong type, is `ConfigError.PARSE` as serde's `deny_unknown_fields` and types
# refuse them. The tests that read a file (`from_file`, its read error) wait for komira's trusted open (step K57):
# the package reads the allow-list from its text.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_oidc import (
    AllowList,
    ConfigError,
    DEFAULT_MAX_LIFETIME_SECS,
    MAX_LIFETIME_CEILING_SECS,
    OidcConfig,
)

comptime _FULL = (
    'issuer = "https://i.example"\n'
    'audience = "a"\n'
    'repository_id = "1"\n'
    'job_workflow_ref = ["o/r/.github/workflows/w.yml@refs/heads/main"]\n'
    'refs = ["refs/heads/main"]\n'
)
comptime _PREFIX = "remote_operator: "


def _config_with(extra: String) -> String:
    return String("[remote_operator]\n") + extra


def _replace(text: String, frm: String, to: String) raises -> String:
    """`text` with the first `frm` written as `to`; raises when `frm` is not in it, so a case cannot pass by changing nothing."""
    var at = text.find(frm).or_else(-1)
    if at < 0:
        raise Error(frm + " is not in the text")
    var bytes = text.byte_length()
    return String(text[byte=0:at]) + to + String(text[byte = at + frm.byte_length() : bytes])


def _refusal(text: String) raises -> ConfigError:
    """The error `text` is refused with; raises when it is taken as an allow-list."""
    var caught = Optional[ConfigError]()
    try:
        _ = OidcConfig.parse(text)
    except e:
        caught = Optional[ConfigError](e)
    if not caught:
        raise Error(String("the text was taken: ") + text)
    return caught.take()


def _invalid(text: String, why: String) raises:
    """`text` is refused as an invalid value, with exactly the message `remote_operator: <why>`."""
    var e = _refusal(text)
    assert_equal(e.kind, ConfigError.INVALID)
    assert_equal(String(e), _PREFIX + why)


def _unreadable(text: String) raises:
    """`text` is refused as not the table's TOML: a syntax error, an unknown key or a value of the wrong type."""
    var e = _refusal(text)
    assert_equal(e.kind, ConfigError.PARSE)
    assert_true(String(e).startswith(_PREFIX))


def _list(items: List[String]) -> String:
    """`items` as `[a, b]`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += items[i]
    return out + "]"


# Proves the full table is read into every field of the entry, and the values it leaves out are None or empty.
# Catches a field read from the wrong key, or a default where the file's value should be.
def test_the_full_table_is_read_into_the_entry() raises:
    var c = OidcConfig.parse(_config_with(_FULL))
    assert_equal(c.issuer, "https://i.example")
    assert_equal(c.audience, "a")
    assert_equal(c.repository_id, "1")
    assert_false(Bool(c.repository))
    assert_equal(_list(c.job_workflow_refs), "[o/r/.github/workflows/w.yml@refs/heads/main]")
    assert_equal(_list(c.refs), "[refs/heads/main]")
    assert_equal(len(c.environments), 0)
    assert_false(Bool(c.services))
    assert_false(Bool(c.host_groups))
    var named = OidcConfig.parse(
        _config_with(_FULL + 'repository = "o/r"\nenvironments = ["canary", "prod"]\nrunner_environment = "self-hosted"\n')
    )
    assert_equal(named.repository.value(), "o/r")
    assert_equal(_list(named.environments), "[canary, prod]")
    assert_equal(named.runner_environment, "self-hosted")


# Proves every value that decides who is let in is required: dropping each one is refused with its own text, and so is
# an `issuer` that is not an https URL without a trailing slash. Catches a default for any required key.
def test_the_allow_list_requires_every_deciding_value() raises:
    var full = OidcConfig.parse(_config_with(_FULL))
    assert_equal(full.issuer, "https://i.example")
    assert_equal(full.audience, "a")
    assert_equal(full.repository_id, "1")
    assert_equal(_list(full.job_workflow_refs), "[o/r/.github/workflows/w.yml@refs/heads/main]")
    assert_equal(_list(full.refs), "[refs/heads/main]")
    _invalid(_config_with(_replace(_FULL, 'issuer = "https://i.example"\n', "")), "issuer is required")
    _invalid(_config_with(_replace(_FULL, 'audience = "a"\n', "")), "audience is required")
    _invalid(_config_with(_replace(_FULL, 'repository_id = "1"\n', "")), "repository_id is required")
    _invalid(
        _config_with(_replace(_FULL, 'job_workflow_ref = ["o/r/.github/workflows/w.yml@refs/heads/main"]\n', "")),
        "job_workflow_ref is required",
    )
    _invalid(
        _config_with(_replace(_FULL, 'refs = ["refs/heads/main"]\n', "")),
        "refs or environments is required: name the branch or the protected environment a deploy runs from",
    )
    _invalid("", "the [remote_operator] table is absent")
    var envs = _replace(_FULL, 'refs = ["refs/heads/main"]', 'environments = ["canary"]')
    var only_envs = OidcConfig.parse(_config_with(envs))
    assert_equal(len(only_envs.refs), 0)
    assert_equal(_list(only_envs.environments), "[canary]")
    assert_equal(only_envs.repository_id, "1")
    var both = OidcConfig.parse(_config_with(_FULL + 'environments = ["canary"]\n'))
    assert_equal(_list(both.refs), "[refs/heads/main]")
    assert_equal(_list(both.environments), "[canary]")
    assert_equal(both.repository_id, "1")


# Proves the values that are present but wrong are refused with their own text: a repository id that is not digits,
# an issuer over http, with a trailing slash, a query, a fragment or nothing after the scheme, an event list that is
# empty or names a pull_request event, a lifetime of 0 or over the ceiling. Catches each check dropped.
def test_the_allow_list_refuses_values_that_are_wrong() raises:
    var issuer = "issuer must be an https:// URL with no trailing slash, query or fragment"
    _invalid(_config_with(_replace(_FULL, '"1"', '"one"')), "repository_id is the repository's numeric id, as a string of digits")
    _invalid(_config_with(_replace(_FULL, "https://i.example", "http://i.example")), issuer)
    _invalid(_config_with(_replace(_FULL, "https://i.example", "https://i.example/")), issuer)
    _invalid(_config_with(_replace(_FULL, "https://i.example", "https://i.example?x=1")), issuer)
    _invalid(_config_with(_replace(_FULL, "https://i.example", "https://i.example#x")), issuer)
    _invalid(_config_with(_replace(_FULL, "https://i.example", "https://")), issuer)
    var events = "event_names must be non-empty and never a pull_request event"
    _invalid(_config_with(_FULL + 'event_names = ["pull_request"]\n'), events)
    _invalid(_config_with(_FULL + 'event_names = ["push", "pull_request_target"]\n'), events)
    _invalid(_config_with(_FULL + "event_names = []\n"), events)
    var lifetime = "max_token_lifetime_secs is 1 to 3600"
    _invalid(_config_with(_FULL + "max_token_lifetime_secs = 0\n"), lifetime)
    _invalid(_config_with(_FULL + "max_token_lifetime_secs = 86400\n"), lifetime)
    _invalid(_config_with(_FULL + "max_token_lifetime_secs = 3601\n"), lifetime)


# Proves the lifetime bounds are inclusive: 1 and the ceiling are read, and the ceiling is 3600. Catches an off-by-one
# at either end of the range.
def test_the_lifetime_limit_may_be_set_between_one_and_the_ceiling() raises:
    assert_equal(OidcConfig.parse(_config_with(_FULL + "max_token_lifetime_secs = 1\n")).max_lifetime_secs, UInt64(1))
    assert_equal(
        OidcConfig.parse(_config_with(_FULL + "max_token_lifetime_secs = 3600\n")).max_lifetime_secs, UInt64(3600)
    )
    assert_equal(MAX_LIFETIME_CEILING_SECS, UInt64(3600))


# Proves an unknown key, and a value of the wrong type, are refused as unreadable: a key the table does not have
# (also one that belongs to another table), a string where a list goes, a list entry that is not a string, a negative
# or quoted lifetime, text that is not TOML. Catches an unknown key ignored, as an allow-list with a misspelt
# `repository_id` would be.
def test_an_unknown_key_or_a_mistyped_value_is_unreadable() raises:
    _unreadable(_config_with(_FULL + "surprise = 1\n"))
    _unreadable(_config_with(_FULL + 'frontend_image_repository = "r.example/x"\n'))
    _unreadable(_config_with(_FULL + 'refs = "refs/heads/main"\n'))
    _unreadable(_config_with(_FULL + "services = [1]\n"))
    _unreadable(_config_with(_FULL + "max_token_lifetime_secs = -1\n"))
    _unreadable(_config_with(_FULL + 'max_token_lifetime_secs = "600"\n'))
    _unreadable(_config_with(_FULL + "audience = 3\n"))
    _unreadable("[remote_operator\n")


# Proves a list entry or a scalar with surrounding space, or empty, is refused whichever key it is in, as a space that
# is part of a value would never match a claim. Catches a list entry or a scalar trimmed (or left alone) instead of
# refused.
def test_an_allow_list_value_with_stray_space_is_refused() raises:
    var blank = " is empty or has surrounding whitespace"
    var entry = " holds an empty entry or one with surrounding whitespace"
    _invalid(_config_with(_FULL + 'repository = " o/r"\n'), "repository" + blank)
    _invalid(_config_with(_FULL + 'repository = ""\n'), "repository" + blank)
    _invalid(_config_with(_FULL + 'runner_environment = ""\n'), "runner_environment" + blank)
    _invalid(_config_with(_FULL + 'event_names = ["push", ""]\n'), "event_names" + entry)
    _invalid(_config_with(_FULL + 'event_names = [" push"]\n'), "event_names" + entry)
    _invalid(_config_with(_replace(_FULL, '"a"', '" a"')), "audience" + blank)
    _invalid(_config_with(_replace(_FULL, '"a"', '"a "')), "audience" + blank)
    _invalid(_config_with(_replace(_FULL, '["refs/heads/main"]', '["refs/heads/main", " x"]')), "refs" + entry)
    _invalid(
        _config_with(_replace(_FULL, '["o/r/.github/workflows/w.yml@refs/heads/main"]', '[""]')),
        "job_workflow_ref" + entry,
    )
    _invalid(_config_with(_FULL + 'environments = ["canary "]\n'), "environments" + entry)


# Proves the defaults that remain are the narrow ones: push and workflow_dispatch, a GitHub-hosted runner, a
# lifetime of 600 s. Catches a default widened (pull_request, a self-hosted runner) or a ceiling used as the default.
def test_the_allow_list_defaults_are_narrow() raises:
    var c = OidcConfig.parse(_config_with(_FULL))
    assert_equal(_list(c.event_names), "[push, workflow_dispatch]")
    assert_equal(c.runner_environment, "github-hosted")
    assert_equal(c.max_lifetime_secs, UInt64(600))
    assert_equal(DEFAULT_MAX_LIFETIME_SECS, UInt64(600))


# Proves a `[remote_operator]` table sits in a `coordinator.toml` beside other tables, which are ignored (a misspelt
# key inside the table is still refused, above). Catches a reader that refuses the other tables of the file.
def test_the_table_may_sit_beside_other_tables() raises:
    var text = String("[server]\nanything = 1\n\n") + _config_with(_FULL)
    var config = OidcConfig.parse(text)
    assert_equal(config.issuer, "https://i.example")
    assert_equal(config.repository_id, "1")
    assert_equal(_list(config.job_workflow_refs), "[o/r/.github/workflows/w.yml@refs/heads/main]")
    assert_equal(_list(config.refs), "[refs/heads/main]")
    var list = AllowList.parse(text)
    var entries = list.entries()
    assert_equal(len(entries), 1)
    assert_true(entries[0] == config)
    assert_equal(list.issuer(), "https://i.example")


# Proves a table that is not a table, and several entries read as one, are refused with their own text, and an entry
# list of one is one entry. Catches the several-entry file read as its first entry, which would let the others in
# silently be ignored.
def test_the_table_must_be_one_entry() raises:
    _invalid("remote_operator = 3", "remote_operator is a table or an array of tables")
    _invalid("remote_operator = []", "several [[remote_operator]] entries: read the file as an allow-list")
    var one = String("[[remote_operator]]\n") + _FULL
    var single = OidcConfig.parse(one)
    assert_equal(single.issuer, "https://i.example")
    assert_equal(single.audience, "a")
    assert_equal(single.repository_id, "1")
    assert_equal(_list(single.job_workflow_refs), "[o/r/.github/workflows/w.yml@refs/heads/main]")
    assert_equal(_list(single.refs), "[refs/heads/main]")
    assert_true(single == OidcConfig.parse(_config_with(_FULL)))
    _invalid(one + "[[remote_operator]]\n" + _FULL, "several [[remote_operator]] entries: read the file as an allow-list")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
