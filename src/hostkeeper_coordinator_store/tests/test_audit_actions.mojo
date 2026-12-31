# =============================================================================
# test_audit_actions.mojo -- the action strings of the audit, the entries `about` and `from_peer` make, and the lines the
# audit keeps of an entry's `subject`, `source` and `api_token`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/audit_actions_tests.rs (all seven tests):
# `subject_and_source_are_the_last_keys_of_the_detail_line`,
# `a_line_with_subject_and_source_reads_back_and_the_release_before_reads_it`,
# `a_line_without_subject_or_source_reads_with_neither`,
# `a_line_made_with_an_api_token_is_by_the_owner_and_names_the_token_last`, `the_login_actions_are_the_strings_of_the_design`,
# `the_console_actions_are_the_strings_of_the_design` and `about_sets_the_subject_and_from_peer_the_source_alone`.
#
# Differences from the Rust tests. (1) The Rust tests read the audit file (`<ops-file>.audit`) a store over a file writes;
# the files backend is not ported (Decision D5), so the lines are the ones the fake backend kept (`Fake.audit`) and the text
# is what `AuditLine.to_json` writes: the line is the same JSON the file holds, without its newline. (2) The Rust
# `PreviousLine` (the release before's reader, not strict about the keys it does not know) is the lenient form of
# `AuditLine.from_json` (`strict` false) plus a check of the keys the line holds. (3) The Rust `Operator::by_token` is the
# fleet package's; the store's own test of the `AuditBy` trait is a struct that answers a name and a token.
# One test is added that the Rust file has no counterpart of: `the_other_actions_are_the_strings_of_the_design` holds the
# strings of the MDM, Xcode, maintenance and alert actions (the strings are API: the audit list's filter matches them).
# Not ported: nothing of audit_actions_tests.rs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import member, parse_document, write_text
from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry, AuditLine, Named
from hostkeeper_coordinator_store.audit_actions import (
    ALERT_ACKNOWLEDGE,
    ALERT_REBASELINE,
    API_TOKEN_CREATE,
    API_TOKEN_REVOKE,
    AuditOnly,
    BOOT_DEVICE_SET,
    CONSOLE_CLOSE,
    CONSOLE_COORDINATOR_START,
    CONSOLE_DENIED,
    CONSOLE_OPEN,
    INITIAL_PASSWORD_EXPIRED,
    LOGIN,
    LOGIN_FAILED,
    LOGIN_LOCKED,
    LOGOUT,
    MAINTENANCE_CANCEL,
    MAINTENANCE_PUT_BACK,
    MAINTENANCE_RETRY_HOST,
    MAINTENANCE_SCHEDULE,
    MAINTENANCE_START,
    MAINTENANCE_STEP,
    MDM_ABM_CERT_GET,
    MDM_ABM_TOKEN_PUT,
    MDM_ACME_CREDENTIAL_PUT,
    MDM_CA_CREATED,
    MDM_ENROLL_CONFIRMED,
    MDM_ENROLL_DECLINED,
    MDM_ENROLL_HELD,
    MDM_ENROLLMENT_REPLACED,
    MDM_NAME_SET,
    MDM_PUSH_CERT_PUT,
    MDM_PUSH_CSR,
    MDM_PUSH_REPLY_PUT,
    MDM_REPLACE_REFUSED,
    MDM_SECRET_PUT,
    MDM_SERIAL_MISMATCH,
    MDM_SETTING_SET,
    MDM_TLS_PUT,
    MDM_VERIFY,
    PASSWORD_CHANGED,
    PASSWORD_RESET,
    POWER_ACTION,
    USER_BOOTSTRAP,
    USER_CREATE,
    USER_DELETE,
    USER_DISABLE,
    USER_ENABLE,
    XCODE_PARTIAL_REMOVE,
    XCODE_PUT,
    XCODE_REMOVE,
    about,
    from_peer,
)
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake
from hostkeeper_coordinator_store.role_limits import object_keys
from hostkeeper_coordinator_store.unix_clock import UnixClock

comptime AT: UInt64 = 1_800_000_000


struct _TokenBy(AuditBy, Copyable, Movable):
    """Who an entry is by when the operator called with an API token: the owner's name, and the token's."""

    def __init__(out self):
        pass

    def by_name(self) -> String:
        return String("alice")

    def by_token(self) -> Optional[String]:
        return Optional[String]("alice-bot")


def _store(fake: Fake) -> OpsStore[Fake]:
    """A store over `fake` whose audit lines are stamped `AT`."""
    return ops_on_fake(fake, OpsState()).with_unix(UnixClock.fixed(AT))


def _make(store: OpsStore[Fake], var entry: AuditEntry) raises:
    """One change of nothing but its entry, written before memory."""
    var open = store.open_change(Write.BEFORE_MEMORY)
    _ = store.land(open^, entry^)


def _text_of(fake: Fake, i: Int) -> String:
    """The text the audit keeps of its `i`-th line."""
    return write_text(fake.audit()[i].to_json())


def _strings(*items: StaticString) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(String(item))
    return out^


# Proves: an entry with a subject and one with a source are lines with `subject` and `source` after `reason` in
# `detail`, by exact equality, and an entry with neither has no such key.
# Catches: a subject or source that is dropped, renamed or written as null, or a password or session id that finds its way
# into a line.
def test_subject_and_source_are_the_last_keys_of_the_detail_line() raises:
    var fake = Fake()
    var store = _store(fake)
    var reset = about(Named(String("alice")), String(PASSWORD_RESET), String("bob"))
    reset.reason = Optional[String]("forgotten")
    _make(store, reset^)
    _make(store, from_peer(Named(String("coordinator")), String(LOGIN_FAILED), String("192.0.2.7:51234")))
    _make(store, AuditEntry.new("alice", String(LOGOUT)))
    assert_equal(len(fake.audit()), 3)
    assert_equal(
        _text_of(fake, 0),
        '{"seq":1,"at_unix":1800000000,"by":"alice","action":"password_reset","detail":'
        '{"reason":"forgotten","subject":"bob"}}',
    )
    assert_equal(
        _text_of(fake, 1),
        '{"seq":2,"at_unix":1800000000,"by":"coordinator","action":"login_failed","detail":'
        '{"source":"192.0.2.7:51234"}}',
    )
    assert_equal(_text_of(fake, 2), '{"seq":3,"at_unix":1800000000,"by":"alice","action":"logout","detail":{}}')


# Proves: a line with `subject` and `source` reads back into an entry equal to the one it was made from, and the release
# before reads the same line, keeping its own keys.
# Catches: a subject or source lost on reading back, or a line the release before refuses.
def test_a_line_with_subject_and_source_reads_back_and_the_release_before_reads_it() raises:
    var entry = about(Named(String("alice")), String(USER_CREATE), String("bob"))
    entry.seq = 4
    entry.source = Optional[String]("192.0.2.7:51234")
    entry.reason = Optional[String]("new hire")
    var line = AuditLine.of(entry, AT)
    var text = write_text(line.to_json())

    var back = AuditLine.from_json(parse_document(text), True)
    var logged = back^.into_logged()
    assert_true(logged.entry == entry)

    # The release before reads leniently and knows none of `subject` and `source`: it keeps its own keys.
    var document = parse_document(text)
    var top = object_keys(document)
    assert_equal(String(",").join(top), "seq,at_unix,by,action,detail")
    var old = AuditLine.from_json(document, False)
    assert_equal(old.seq, 4)
    assert_equal(old.by, "alice")
    assert_equal(old.action, "user_create")
    assert_equal(old.detail.reason.value(), "new hire")
    var detail = member(document, "detail", True).value().copy()
    assert_equal(String(",").join(object_keys(detail)), "reason,subject,source")


# Proves: a line the release before wrote, with no `subject`, `source` or `api_token`, reads as an entry with none of
# them.
# Catches: a new key that is required of an old file.
def test_a_line_without_subject_or_source_reads_with_neither() raises:
    var text = '{"seq":1,"at_unix":1,"by":"a","action":"exclude","detail":{"service":"kbf"}}'
    var logged = AuditLine.from_json(parse_document(text), True).into_logged()
    var entry = logged.entry.copy()
    assert_false(entry.subject)
    assert_false(entry.source)
    assert_false(entry.api_token)
    assert_equal(entry.service.value(), "kbf")


# Proves: an entry made by an operator calling with an API token is a line by the owner with `api_token` the last key of
# `detail`, by exact equality; it reads back with the token, and the release before reads it, keeping its own keys; the
# ops state's ring, which the release before reads strictly, holds no `api_token`.
# Catches: a token dropped from the audit, the token named as the actor, and a ring the release before would refuse after
# a rollback.
def test_a_line_made_with_an_api_token_is_by_the_owner_and_names_the_token_last() raises:
    var fake = Fake()
    var store = _store(fake)
    var entry = AuditEntry.of(_TokenBy(), String("exclude"))
    entry.node_id = Optional[String]("s1")
    entry.reason = Optional[String]("disk")
    _make(store, entry^)
    var text = _text_of(fake, 0)
    assert_equal(
        text,
        '{"seq":1,"at_unix":1800000000,"by":"alice","action":"exclude","detail":'
        '{"node_id":"s1","reason":"disk","api_token":"alice-bot"}}',
    )
    var logged = AuditLine.from_json(parse_document(text), True).into_logged()
    var back = logged.entry.copy()
    assert_equal(back.api_token.value(), "alice-bot")
    var old = AuditLine.from_json(parse_document(text), False)
    assert_equal(old.seq, 1)
    assert_equal(old.by, "alice")
    assert_equal(old.detail.reason.value(), "disk")
    var ring = write_text(store.state().to_json())
    assert_true(ring.find('"by":"alice"').or_else(-1) >= 0)
    assert_equal(ring.find("api_token").or_else(-1), -1)


# Proves: the actions of the design's audit table are these exact strings, one for each.
# Catches: a misspelt or renamed action, which the audit list's filter would then miss.
def test_the_login_actions_are_the_strings_of_the_design() raises:
    var got = _strings(
        LOGIN,
        LOGIN_FAILED,
        LOGIN_LOCKED,
        LOGOUT,
        PASSWORD_CHANGED,
        PASSWORD_RESET,
        USER_BOOTSTRAP,
        INITIAL_PASSWORD_EXPIRED,
        USER_CREATE,
        USER_DISABLE,
        USER_ENABLE,
        USER_DELETE,
        API_TOKEN_CREATE,
        API_TOKEN_REVOKE,
    )
    var want = _strings(
        "login",
        "login_failed",
        "login_locked",
        "logout",
        "password_changed",
        "password_reset",
        "user_bootstrap",
        "initial_password_expired",
        "user_create",
        "user_disable",
        "user_enable",
        "user_delete",
        "api_token_create",
        "api_token_revoke",
    )
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


# Proves: the console's actions are the exact strings of the design (decision D4), one for each, and they are the
# audit-only actions and no others: `AuditOnly` names each once, as its string, and a change's action (`include`,
# `login`) is not one.
# Catches: a misspelt or renamed console action, which the audit list's filter would then miss, an audit-only action
# without its string, and a change's action that a store would leave out of the ring it rebuilds at start.
def test_the_console_actions_are_the_strings_of_the_design() raises:
    var all = AuditOnly.all()
    var strings = List[String]()
    for only in all:
        strings.append(String(only.as_str()))
    var constants = _strings(
        CONSOLE_OPEN, CONSOLE_CLOSE, CONSOLE_DENIED, POWER_ACTION, BOOT_DEVICE_SET, CONSOLE_COORDINATOR_START
    )
    var literals = _strings(
        "console_open",
        "console_close",
        "console_denied",
        "power_action",
        "boot_device_set",
        "console_coordinator_start",
    )
    assert_equal(len(strings), 6)
    for i in range(6):
        assert_equal(strings[i], constants[i])
        assert_equal(strings[i], literals[i])
        assert_true(AuditOnly.is_audit_only(strings[i]))
    for change in _strings("include", "login", "console", "mdm_baseline", ""):
        assert_false(AuditOnly.is_audit_only(String(change)), String(change))
    assert_true(AuditOnly.CONSOLE_OPEN == all[0])
    assert_true(AuditOnly.POWER_ACTION != AuditOnly.BOOT_DEVICE_SET)


# Proves: the helpers set only the field they name: `about` the subject, `from_peer` the source.
# Catches: a subject written into the source field or the reverse.
def test_about_sets_the_subject_and_from_peer_the_source_alone() raises:
    var a = about(Named(String("alice")), String("user_delete"), String("bob"))
    assert_equal(a.by, "alice")
    assert_equal(a.action, "user_delete")
    assert_equal(a.subject.value(), "bob")
    assert_false(a.source)
    var p = from_peer(Named(String("coordinator")), String("login_locked"), String("192.0.2.7:1"))
    assert_false(p.subject)
    assert_equal(p.source.value(), "192.0.2.7:1")
    assert_equal(p.seq, 0)
    assert_false(p.api_token)


# Proves: the strings of the MDM setup's, the Xcode store's, the maintenance runs' and the alerts' actions are these
# exact ones (the strings are API).
# Catches: a renamed action that the audit list's filter and an operator's saved query would miss.
def test_the_other_actions_are_the_strings_of_the_design() raises:
    var got = _strings(
        MDM_PUSH_CSR,
        MDM_PUSH_REPLY_PUT,
        MDM_PUSH_CERT_PUT,
        MDM_ABM_CERT_GET,
        MDM_ABM_TOKEN_PUT,
        MDM_NAME_SET,
        MDM_TLS_PUT,
        MDM_ACME_CREDENTIAL_PUT,
        MDM_SECRET_PUT,
        MDM_SETTING_SET,
        MDM_VERIFY,
        MDM_ENROLLMENT_REPLACED,
        MDM_REPLACE_REFUSED,
        MDM_SERIAL_MISMATCH,
        MDM_CA_CREATED,
        MDM_ENROLL_DECLINED,
        MDM_ENROLL_HELD,
        MDM_ENROLL_CONFIRMED,
        XCODE_PUT,
        XCODE_REMOVE,
        XCODE_PARTIAL_REMOVE,
        MAINTENANCE_SCHEDULE,
        MAINTENANCE_CANCEL,
        MAINTENANCE_RETRY_HOST,
        MAINTENANCE_PUT_BACK,
        MAINTENANCE_START,
        MAINTENANCE_STEP,
        ALERT_ACKNOWLEDGE,
        ALERT_REBASELINE,
    )
    var want = _strings(
        "mdm_push_csr",
        "mdm_push_reply_put",
        "mdm_push_cert_put",
        "mdm_abm_cert_get",
        "mdm_abm_token_put",
        "mdm_name_set",
        "mdm_tls_put",
        "mdm_acme_credential_put",
        "mdm_secret_put",
        "mdm_setting_set",
        "mdm_verify",
        "mdm_enrollment_replaced",
        "mdm_replace_refused",
        "mdm_serial_mismatch",
        "mdm_ca_created",
        "mdm_enroll_declined",
        "mdm_enroll_held",
        "mdm_enroll_confirmed",
        "xcode_put",
        "xcode_remove",
        "xcode_partial_remove",
        "maintenance_schedule",
        "maintenance_cancel",
        "maintenance_retry_host",
        "maintenance_put_back",
        "maintenance_start",
        "maintenance_step",
        "alert_acknowledge",
        "alert_rebaseline",
    )
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
