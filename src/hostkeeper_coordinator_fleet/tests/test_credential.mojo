# =============================================================================
# test_credential.mojo -- `Credential` and the `CredentialCheck` port (credential.mojo).
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_tunnel.rs: `Credential::of_bearer` has no Rust test of its own (the tunnel tests
# reach it through the route); the cases below are the three of its `match` and the equality the tunnel table relies on.
# `credential_holds` is the api package's to implement over its tokens, accounts and sessions; here a fake of the port proves
# the trait is what a caller can be generic over.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.caller import Operator, TokenName
from hostkeeper_coordinator_fleet.credential import Credential, CredentialCheck


struct _Holds(CredentialCheck, Copyable, Movable):
    """A check that holds exactly the credentials of the one operator it was made for."""

    var operator: String
    var credential: Credential

    def __init__(out self, operator: String, var credential: Credential):
        self.operator = operator.copy()
        self.credential = credential^

    def credential_holds(self, operator: String, credential: Credential) -> Bool:
        return operator == self.operator and credential == self.credential


def _still[C: CredentialCheck](check: C, operator: String, credential: Credential) -> Bool:
    return check.credential_holds(operator, credential)


# Proves: a bearer with no API token calls under a token of the tokens file.
# Catches: a signed-in or tokens-file operator being held to an API token it does not have.
def test_a_bearer_with_no_api_token_is_a_token_of_the_tokens_file() raises:
    var operator = Operator.named(TokenName.parse("alice"))
    var credential = Credential.of_bearer(operator)
    assert_true(credential == Credential.token())
    assert_equal(credential.kind, Credential.TOKEN)


# Proves: a bearer that called with an API token calls under that token, by its name.
# Catches: an API-token tunnel that outlives its token because it was held only to the owner's tokens-file entry.
def test_a_bearer_with_an_api_token_is_that_token() raises:
    var operator = Operator.with_token(TokenName.parse("alice"), TokenName.parse("ci-laptop"))
    var credential = Credential.of_bearer(operator)
    assert_true(credential == Credential.api_token("ci-laptop"))
    assert_equal(credential.kind, Credential.API_TOKEN)
    assert_equal(credential.name, "ci-laptop")


# Proves: the three kinds and the names and keys inside them are told apart, and each writes as its kind.
# Catches: two credentials of one operator that compare equal, so that one's revocation passes for the other's.
def test_credentials_differ_by_kind_name_and_key() raises:
    assert_true(Credential.token() != Credential.api_token("a"))
    assert_true(Credential.api_token("a") != Credential.api_token("b"))
    assert_true(Credential.api_token("a") == Credential.api_token("a"))
    assert_true(Credential.session("k1") != Credential.session("k2"))
    assert_true(Credential.session("k1") == Credential.session("k1"))
    assert_true(Credential.session("a") != Credential.api_token("a"))
    assert_equal(String(Credential.token()), "token")
    assert_equal(String(Credential.api_token("a")), "api token a")
    assert_equal(String(Credential.session("k1")), "session")
    assert_equal(Credential.session("k1").key, "k1")


# Proves: a function generic over the port asks it with the operator and the credential it was given.
# Catches: a port whose operator and credential arguments are swapped or dropped.
def test_the_port_is_asked_with_the_operator_and_the_credential() raises:
    var check = _Holds("alice", Credential.session("k1"))
    assert_true(_still(check, "alice", Credential.session("k1")))
    assert_false(_still(check, "bob", Credential.session("k1")))
    assert_false(_still(check, "alice", Credential.session("k2")))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
