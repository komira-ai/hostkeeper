# =============================================================================
# test_allow_list_forms.mojo -- the allow-list with several entries, and the forms of the file that could be read two
# ways.
# =============================================================================
#
# The port of the file-reading tests of crates/hostkeeper-oidc/src/tests_entries.rs: the single-table form is one
# entry, `[[remote_operator]]` is a list of entries, an entry's `services` and `host_groups` are carried as written
# (absent, empty and listed are three different things), and a file that could be read two ways is refused with its
# own text. The tests that put tokens through the verifier are in test_entries.mojo; the test that reads a file waits
# for komira's trusted open (step K57).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_oidc import AllowList, ConfigError, OidcConfig
from hostkeeper_testkit import AUDIENCE, STATIC_ISSUER, WORKFLOW

comptime _OTHER_WORKFLOW = "komira-ai/jobscheduler/.github/workflows/release.yml@refs/heads/main"
comptime _PREFIX = "remote_operator: "


def _entry(header: String, id: String, workflow: String, extra: String) -> String:
    return (
        header
        + '\nissuer = "'
        + String(STATIC_ISSUER)
        + '"\naudience = "'
        + String(AUDIENCE)
        + '"\nrepository_id = "'
        + id
        + '"\njob_workflow_ref = ["'
        + workflow
        + '"]\nrefs = ["refs/heads/main"]\n'
        + extra
        + "\n"
    )


def _two_entries() -> String:
    return _entry("[[remote_operator]]", "4242", WORKFLOW, "") + _entry(
        "[[remote_operator]]",
        "777",
        _OTHER_WORKFLOW,
        'services = ["jobscheduler", "jobscheduler-worker"]',
    )


def _list(items: Optional[List[String]]) -> String:
    """`items` as `none` for absent, else `[a, b]`."""
    if not items:
        return String("none")
    var out = String("[")
    var held = items.value().copy()
    for i in range(len(held)):
        if i > 0:
            out += ", "
        out += held[i]
    return out + "]"


def _allow_refusal(text: String) raises -> ConfigError:
    var caught = Optional[ConfigError]()
    try:
        _ = AllowList.parse(text)
    except e:
        caught = Optional[ConfigError](e)
    if not caught:
        raise Error(String("the text was taken: ") + text)
    return caught.take()


def _invalid(text: String, why: String) raises:
    var e = _allow_refusal(text)
    assert_equal(e.kind, ConfigError.INVALID)
    assert_equal(String(e), _PREFIX + why)


def _unreadable(text: String) raises:
    var e = _allow_refusal(text)
    assert_equal(e.kind, ConfigError.PARSE)
    assert_true(String(e).startswith(_PREFIX))


def _replace(text: String, frm: String, to: String) raises -> String:
    var at = text.find(frm).or_else(-1)
    if at < 0:
        raise Error(frm + " is not in the text")
    var bytes = text.byte_length()
    return String(text[byte=0:at]) + to + String(text[byte = at + frm.byte_length() : bytes])


# Proves the single `[remote_operator]` table means what it meant: it parses to one entry that names no services
# (None, which the coordinator reads as its legacy service) and no host groups, and OidcConfig.parse and
# AllowList.parse read it alike. Catches an entry list that is not the one entry, or services defaulted to empty.
def test_the_single_table_form_is_one_entry_that_names_no_services() raises:
    var text = _entry("[remote_operator]", "4242", WORKFLOW, "")
    var list = AllowList.parse(text)
    var entries = list.entries()
    assert_equal(len(entries), 1)
    assert_true(entries[0] == OidcConfig.parse(text))
    assert_equal(_list(entries[0].services), "none")
    assert_equal(_list(entries[0].host_groups), "none")
    assert_equal(list.issuer(), STATIC_ISSUER)
    assert_true(AllowList.of(OidcConfig.parse(text)).entries()[0] == entries[0])


# Proves an entry's `services` list is carried: a list is kept in order, an empty list is Some of none (the token may
# set no service), and a list with a blank or padded name is refused. Catches `services = []` refused (a coordinator
# with no services could then not start) or read as the legacy service.
def test_an_entry_may_name_its_services() raises:
    var some = AllowList.parse(_entry("[remote_operator]", "4242", WORKFLOW, 'services = ["a", "b"]'))
    assert_equal(_list(some.entries()[0].services), "[a, b]")
    var none = AllowList.parse(_entry("[remote_operator]", "4242", WORKFLOW, "services = []"))
    assert_equal(_list(none.entries()[0].services), "[]")
    var _bads: List[String] = ['services = [" a"]', 'services = [""]', 'services = ["a "]']
    for bad in _bads:
        _invalid(
            _entry("[remote_operator]", "4242", WORKFLOW, bad),
            "services holds an empty entry or one with surrounding whitespace",
        )


# Proves an entry's `host_groups` is carried: absent is None (any group that lists its services), `[]` is Some of
# none, and a list is kept in order. Catches an absent key read as an empty list, which would refuse every group.
def test_an_entry_may_name_its_host_groups() raises:
    var absent = AllowList.parse(_entry("[remote_operator]", "4242", WORKFLOW, ""))
    assert_equal(_list(absent.entries()[0].host_groups), "none")
    var none = AllowList.parse(_entry("[remote_operator]", "4242", WORKFLOW, "host_groups = []"))
    assert_equal(_list(none.entries()[0].host_groups), "[]")
    var some = AllowList.parse(_entry("[remote_operator]", "4242", WORKFLOW, 'host_groups = ["canary", "fleet-2"]'))
    assert_equal(_list(some.entries()[0].host_groups), "[canary, fleet-2]")


# Proves a `host_groups` name is carried as written: whether it is a host group name is the coordinator's check at
# start, so this package keeps no grammar of its own. Catches a grammar check here, which would refuse a name the
# coordinator accepts (or the reverse).
def test_a_host_group_name_is_carried_as_written() raises:
    var text = _entry("[remote_operator]", "4242", WORKFLOW, 'host_groups = ["Canary", "a--b"]')
    assert_equal(_list(AllowList.parse(text).entries()[0].host_groups), "[Canary, a--b]")


# Proves an empty or padded `host_groups` entry is refused as an empty or padded `services` entry is, with the
# whole text, and a duplicate is not refused. Catches the blank check missing for host groups, or a duplicate
# refused.
def test_a_blank_or_padded_host_group_is_refused_and_a_duplicate_is_not() raises:
    var _bads: List[String] = ['host_groups = [""]', 'host_groups = [" a"]', 'host_groups = ["a "]']
    for bad in _bads:
        _invalid(
            _entry("[remote_operator]", "4242", WORKFLOW, bad),
            "host_groups holds an empty entry or one with surrounding whitespace",
        )
    var twice = _entry("[remote_operator]", "4242", WORKFLOW, 'host_groups = ["a", "a"]')
    assert_equal(_list(AllowList.parse(twice).entries()[0].host_groups), "[a, a]")


# Proves two entries are read in file order, each with its own services. Catches entries merged, reordered or sharing
# one entry's list.
def test_two_entries_are_read_in_file_order() raises:
    var list = AllowList.parse(_two_entries())
    var entries = list.entries()
    assert_equal(len(entries), 2)
    assert_equal(entries[0].repository_id, "4242")
    assert_equal(_list(entries[0].services), "none")
    assert_equal(entries[1].repository_id, "777")
    assert_equal(_list(entries[1].services), "[jobscheduler, jobscheduler-worker]")


# Proves a mix of `[remote_operator]` and `[[remote_operator]]` is refused in either order, and so are an empty list, a
# scalar, an array of scalars and an absent table, and several entries read as one. Catches a form that could be read
# two ways accepted, so an allow-list means one thing to the operator and another to the verifier.
def test_forms_that_can_be_read_two_ways_are_refused() raises:
    var one = _entry("[remote_operator]", "4242", WORKFLOW, "")
    var many = _entry("[[remote_operator]]", "777", _OTHER_WORKFLOW, "")
    _unreadable(one + many)
    _unreadable(many + one)
    _invalid("remote_operator = []", "the [[remote_operator]] list is empty")
    _invalid("remote_operator = 3", "remote_operator is a table or an array of tables")
    _unreadable("remote_operator = [1]")
    _invalid("", "the [remote_operator] table is absent")
    var several = Optional[ConfigError]()
    try:
        _ = OidcConfig.parse(_two_entries())
    except e:
        several = Optional[ConfigError](e)
    assert_true(Bool(several))
    assert_equal(several.value().kind, ConfigError.INVALID)
    assert_equal(
        String(several.value()), _PREFIX + "several [[remote_operator]] entries: read the file as an allow-list"
    )
    var single = OidcConfig.parse(many)
    assert_equal(single.repository_id, "777")
    assert_equal(single.issuer, String(STATIC_ISSUER))
    assert_equal(single.audience, String(AUDIENCE))
    assert_equal(len(single.job_workflow_refs), 1)
    assert_equal(single.job_workflow_refs[0], String(_OTHER_WORKFLOW))
    assert_equal(_list(single.services), "none")


# Proves two entries for the same repository and workflow are refused at load, also when the workflow is one of
# several, and the refusal names the repository; the same workflow of different repositories, and the same
# repository with different workflows, are not duplicates. Catches a duplicate let through (the entry that would admit
# a token is then the first by accident), or a refusal of entries that differ.
def test_two_entries_for_one_repository_and_workflow_are_refused() raises:
    var a = _entry("[[remote_operator]]", "4242", WORKFLOW, "")
    var again = _entry("[[remote_operator]]", "4242", WORKFLOW, 'services = ["x"]')
    var why = "two entries for repository_id 4242 share a job_workflow_ref"
    _invalid(a + again, why)
    var wider = _replace(
        _entry("[[remote_operator]]", "4242", _OTHER_WORKFLOW, ""),
        '["' + String(_OTHER_WORKFLOW) + '"]',
        '["' + String(_OTHER_WORKFLOW) + '", "' + String(WORKFLOW) + '"]',
    )
    _invalid(a + wider, why)
    var other_workflow = AllowList.parse(a + _entry("[[remote_operator]]", "4242", _OTHER_WORKFLOW, "")).entries()
    assert_equal(len(other_workflow), 2)
    assert_equal(other_workflow[0].repository_id, "4242")
    assert_equal(other_workflow[0].job_workflow_refs[0], String(WORKFLOW))
    assert_equal(other_workflow[1].repository_id, "4242")
    assert_equal(other_workflow[1].job_workflow_refs[0], String(_OTHER_WORKFLOW))
    var other_repository = AllowList.parse(a + _entry("[[remote_operator]]", "9", WORKFLOW, "")).entries()
    assert_equal(len(other_repository), 2)
    assert_equal(other_repository[0].repository_id, "4242")
    assert_equal(other_repository[1].repository_id, "9")
    assert_equal(other_repository[1].job_workflow_refs[0], String(WORKFLOW))


# Proves entries of different issuers are refused (the keys are one issuer's), and an entry that is itself invalid, or
# has an unknown key, refuses the file. Catches an allow-list of two issuers, whose keys the verifier would take from
# one.
def test_entries_share_an_issuer_and_each_must_be_valid() raises:
    var a = _entry("[[remote_operator]]", "4242", WORKFLOW, "")
    var b = _replace(
        _entry("[[remote_operator]]", "777", _OTHER_WORKFLOW, ""), STATIC_ISSUER, "https://other.example"
    )
    _invalid(a + b, "entries name different issuers: the keys are one issuer's")
    _invalid(
        a + _entry("[[remote_operator]]", "x", _OTHER_WORKFLOW, ""),
        "repository_id is the repository's numeric id, as a string of digits",
    )
    _unreadable(a + _entry("[[remote_operator]]", "777", _OTHER_WORKFLOW, "surprise = 1"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
