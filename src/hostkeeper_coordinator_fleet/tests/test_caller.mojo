# =============================================================================
# test_caller.mojo -- who calls, and the checks every operator call makes first.
# =============================================================================
#
# New behaviour tests of the leaf types of crates/hostkeeper-coordinator/src/operator.rs (`Caller`, `Denied`, `valid_reason`,
# `optional_reason`, `entry_proto`, the `From<Denied>` and `From<OpsError>` of the refusals) and of tokens.rs (`TokenName`,
# `Operator`, which `accounts` held no value type for), which the Rust crate tests through the calls that use them
# (marks_tests.rs, audit_refusal_tests.rs, accounts_tests.rs). The refusals of the other services (`changing!` for them) are
# the steps' that port those calls; the tokens file, the bearer lookup and `Coordinator::caller` are H11's (the login row).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.entry import Actor
from hostkeeper_proto.operator import AlertsRefusal, HostsRefusal, ReleasesRefusal

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.errors import IoError, OpsError, StoreError
from hostkeeper_coordinator_store.errors_accounts import TokenNameError

from hostkeeper_coordinator_fleet.caller import (
    Caller,
    Denied,
    Operator,
    TokenName,
    actor_of,
    entry_proto,
    hosts_refusal_of,
    optional_reason,
    refusal_of,
    valid_reason,
)


def _name(text: String) raises -> TokenName:
    return TokenName.parse(text)


def _refused(text: String) -> String:
    """The text a token name is refused with; empty when it is not."""
    try:
        _ = TokenName.parse(text)
    except why:
        return String(why)
    return String()



def _denied(caller: Caller) -> Denied:
    """Why the caller is no operator; the refusal of none when it is one."""
    try:
        _ = caller.operator()
    except why:
        return why.copy()
    return Denied(0)


# Proves: a token name is 1 to 32 bytes of a-z, 0-9 and -, and none of the names the audit uses for changes that are not an
# operator's; each refusal says which, word for word.
# Catches: a name of 33 bytes, an upper-case or underscored one, or `ci` taken by an operator (its changes read as CI's).
def test_a_token_name_is_a_label_the_audit_does_not_use() raises:
    """A token name is a label the audit does not use."""
    assert_equal(_name("ops-1").as_str(), "ops-1")
    assert_equal(_name("a" * 32).as_str(), "a" * 32)
    var grammar = String("a token name is 1 to 32 bytes of a-z, 0-9 and -")
    assert_equal(_refused(""), grammar)
    assert_equal(_refused("a" * 33), grammar)
    assert_equal(_refused("Ops"), grammar)
    assert_equal(_refused("ops_1"), grammar)
    var names = List[String]()
    names.append("coordinator")
    names.append("ci")
    names.append("mdm-nonce")
    names.append("inventory")
    names.append("mdm-gate")
    for i in range(len(names)):
        assert_equal(
            _refused(names[i]),
            String(
                "a token may not be named ",
                names[i],
                ": the audit uses that name for changes that are not an operator's",
            ),
        )
    assert_true(TokenNameError.reserved("ci") == TokenNameError.reserved("ci"))


# Proves: an operator who called with a token of the tokens file acts as its own name with no API token; one who called with an
# API token acts as the user who owns it and records the token, and both give the audit their name and token.
# Catches: an API token's call recorded under the token's name, and a call with no token recorded with one.
def test_an_operator_acts_as_its_name_and_records_the_api_token_it_called_with() raises:
    """An operator acts as its name and records the API token it called with."""
    var plain = Operator.named(_name("ana"))
    assert_equal(plain.name(), "ana")
    assert_false(Bool(plain.api_token()))
    assert_equal(plain.by_name(), "ana")
    assert_false(Bool(plain.by_token()))
    var owned = Operator.with_token(_name("ana"), _name("laptop"))
    assert_equal(owned.name(), "ana")
    assert_equal(owned.api_token().value(), "laptop")
    assert_equal(owned.by_token().value(), "laptop")
    assert_true(owned != plain)
    assert_true(plain == Operator.named(_name("ana")))
    var entry = AuditEntry.of(owned, "retry")
    assert_equal(entry.by, "ana")
    assert_equal(entry.api_token.value(), "laptop")


# Proves: an operator is the one caller an operator's call lets through; a CI token is refused `forbidden` and no token, or any
# other, `unauthorized`; the refusal of each service is its enum's own value for the two.
# Catches: a CI token that reaches an operator's call, and a refusal enum whose `forbidden` is another number than the proto's.
def test_only_an_operator_is_let_through_and_a_refusal_has_its_enums_value() raises:
    """Only an operator is let through; a refusal has its enum's value."""
    var ana = Operator.named(_name("ana"))
    assert_equal(Caller.of_operator(ana.copy()).operator().name(), "ana")
    var forbidden = Denied(Denied.FORBIDDEN)
    var unauthorized = Denied(Denied.UNAUTHORIZED)
    assert_true(_denied(Caller.ci()) == forbidden)
    assert_true(_denied(Caller.anonymous()) == unauthorized)
    assert_equal(refusal_of[HostsRefusal](forbidden).value, HostsRefusal.HOSTS_REFUSAL_FORBIDDEN)
    assert_equal(refusal_of[HostsRefusal](unauthorized).value, HostsRefusal.HOSTS_REFUSAL_UNAUTHORIZED)
    assert_equal(refusal_of[ReleasesRefusal](forbidden).value, ReleasesRefusal.RELEASES_REFUSAL_FORBIDDEN)
    assert_equal(refusal_of[AlertsRefusal](unauthorized).value, AlertsRefusal.ALERTS_REFUSAL_UNAUTHORIZED)
    assert_equal(String(forbidden), "forbidden")
    assert_equal(String(unauthorized), "unauthorized")


# Proves: a reason is 1 to 256 bytes once trimmed, with no control character (a newline, a delete, a C1 control), and is the
# trimmed text; a call whose reason may be left out takes a blank one as none and refuses an invalid one.
# Catches: a reason of 257 bytes kept, a reason with a line break kept (it would split the audit line), an untrimmed reason, and
# a blank optional reason refused.
def test_a_reason_is_trimmed_text_of_one_to_256_bytes_with_no_control_character() raises:
    """A reason is trimmed text of 1 to 256 bytes with no control character."""
    assert_equal(valid_reason("  lock fixed \t").value(), "lock fixed")
    assert_equal(valid_reason("a" * 256).value(), "a" * 256)
    assert_false(Bool(valid_reason("a" * 257)))
    assert_false(Bool(valid_reason("")))
    assert_false(Bool(valid_reason("  \n ")))
    assert_false(Bool(valid_reason("two\nlines")))
    assert_false(Bool(valid_reason("tab\there")))
    assert_false(Bool(valid_reason("del" + chr(127))))
    assert_false(Bool(valid_reason("c1" + chr(133))))
    assert_equal(valid_reason("caf" + chr(233)).value(), "caf" + chr(233))
    var blank = optional_reason("   ")
    assert_true(blank.valid)
    assert_false(Bool(blank.reason))
    var given = optional_reason(" why ")
    assert_true(given.valid)
    assert_equal(given.reason.value(), "why")
    var bad = optional_reason("two\nlines")
    assert_false(bad.valid)
    assert_false(Bool(bad.reason))


def _entry() -> AuditEntry:
    var entry = AuditEntry.new("ana", "retry")
    entry.seq = 7
    entry.service = Optional[String]("web")
    entry.node_id = Optional[String]("d1")
    entry.reason = Optional[String]("lock fixed")
    entry.host_group = Optional[String]("farm")
    entry.api_token = Optional[String]("laptop")
    return entry^


# Proves: the actor of an entry is the coordinator for `coordinator`, CI for `ci` and an operator for any other name; the
# entry as the proto says it names every field but the time, and the name of whoever made it.
# Catches: a change by CI shown as an operator's, and a time or an API token lost on the way to the answer.
def test_an_entry_is_told_as_the_proto_says_it_without_its_time() raises:
    """An entry is told as the proto says it, without its time."""
    assert_equal(actor_of("coordinator").value, Actor.ACTOR_COORDINATOR)
    assert_equal(actor_of("ci").value, Actor.ACTOR_CI)
    assert_equal(actor_of("ana").value, Actor.ACTOR_OPERATOR)
    var told = entry_proto(_entry())
    assert_equal(told.seq, 7)
    assert_equal(told.by.value, Actor.ACTOR_OPERATOR)
    assert_equal(told.action, "retry")
    assert_equal(told.service.value(), "web")
    assert_equal(told.node_id.value(), "d1")
    assert_equal(told.reason.value(), "lock fixed")
    assert_false(Bool(told.at_unix))
    assert_equal(told.by_name.value(), "ana")
    assert_equal(told.host_group.value(), "farm")
    assert_equal(told.api_token.value(), "laptop")
    var bare = entry_proto(AuditEntry.new("ci", "set_desired"))
    assert_equal(bare.by.value, Actor.ACTOR_CI)
    assert_false(Bool(bare.service))
    assert_false(Bool(bare.api_token))


# Proves: a change whose audit line could not be appended is refused `audit_unavailable`, and any other failure of the store
# `store_failed`.
# Catches: an audit failure answered as a store failure (the operator would retry a change that stands), and the reverse.
def test_a_change_that_cannot_be_written_is_refused_by_why() raises:
    """A change that cannot be written is refused by why."""
    var audit = OpsError.audit_unavailable(IoError.other("disk full"))
    assert_equal(hosts_refusal_of(audit).value, HostsRefusal.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    var io = OpsError.io(StoreError(StoreError.IO))
    assert_equal(hosts_refusal_of(io).value, HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    assert_equal(hosts_refusal_of(OpsError.desired_changed()).value, HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
