# =============================================================================
# test_ssh_ledger.mojo -- the audit chain, the detail JSON and the memory ledger (ssh_ledger, ssh_ledger_memory, ssh_ledger_any).
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/ssh_ledger_tests.rs, each under its Rust name:
# - the_chain_hash_is_pinned_by_values_made_outside_the_code: the same values, as bytes the SHA-256 of aws-lc gives.
# - the_details_are_json_objects_with_the_reason_escaped.
# - the_memory_ledger_records_a_certificate_with_its_line_and_chains_the_lines: the conformance case of the ledgers, run on the memory
#   ledger and on `AnyLedger` over it.
# - the_memory_ledger_revokes_what_is_not_expired_or_revoked_and_counts_it: the same, on both.
# - a_refused_call_is_a_line_and_a_ledger_that_cannot_write_records_nothing: the two cases of the conformance suite, on both.
# - the_memory_ledger_lists_the_revoked_unexpired_serials_of_one_host: the conformance case, on both.
# - the_memory_ledger_keeps_a_revoked_serial_through_the_second_its_certificate_expires: a part of the same conformance case (the
#   second `expires_unix` itself, and the one after it), on both.
# The suite itself is in the module ssh_ledger_conformance; the Postgres ledger runs it in test_pg_ssh_ledger.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_ssh.ssh_ledger import (
    Issue,
    LedgerError,
    Line,
    Revocation,
    chain_hash,
    denied_detail,
    genesis,
    json_string,
    revoke_detail,
    revoke_subject,
    signed_detail,
)
from hostkeeper_coordinator_ssh.ssh_ledger_conformance import (
    MemoryProbe,
    case_a_ledger_that_cannot_write_records_nothing,
    case_a_refusal_is_a_line_of_the_chain,
    case_a_revoke_counts_what_is_newly_revoked_and_says_so,
    case_issue_records_the_certificate_and_chains_its_line,
    case_the_revoked_serials_are_the_unexpired_ones_of_the_host,
)

comptime AT: UInt64 = 1_800_000_000


def _hex(bytes: List[UInt8]) -> String:
    var digits = "0123456789abcdef"
    var out = String()
    for i in range(len(bytes)):
        out += String(digits[byte = Int(bytes[i]) >> 4])
        out += String(digits[byte = Int(bytes[i]) & 15])
    return out^


def _line(subject: Optional[String], by: String, action: String, detail: String) -> Line:
    return Line(AT, by.copy(), action.copy(), subject.copy(), detail.copy())


def _issue(operator: String, host: String, ttl: UInt64, token: Optional[String]) -> Issue:
    return Issue(operator.copy(), token.copy(), host.copy(), String("SHA256:abc"), ttl, String('a "quoted" reason'))


# Proves: the hash of a row is SHA-256 over the hash before it and each field with its length in eight big-endian bytes in front,
# by exact values made outside this code: the first row after 32 zero bytes, a row with no subject (the same as an empty one), and a
# row chained to the first.
# Catches: a chain whose hash changes with the code (a break in every row ever written), and fields that run together.
def test_the_chain_hash_is_pinned_by_values_made_outside_the_code() raises:
    var first = _line(Optional[String]("node-07"), "alice", "ssh_cert_signed", '{"serial":1}')
    var one = chain_hash(genesis(), first)
    assert_equal(_hex(one), "4b9ff11dbc0eb5c40c681f6f68d214bf8cceaddb19701aef6d5d81c9638c425a")
    var denied = _line(Optional[String](), "alice", "ssh_denied", '{"why":"x"}')
    assert_equal(_hex(chain_hash(genesis(), denied)), "5436f17bb4968df2302685fd928e9f248893817c948ce43db108a4150dbc2f3c")
    assert_equal(
        chain_hash(genesis(), denied),
        chain_hash(genesis(), _line(Optional[String](""), "alice", "ssh_denied", '{"why":"x"}')),
    )
    var second = Line(
        AT + 1,
        String("bob"),
        String("ssh_revoke"),
        Optional[String]("alice"),
        String('{"revoked":1,"operator":"alice"}'),
    )
    assert_equal(_hex(chain_hash(one, second)), "eb58077a5f2f80054232ca5c730fca594820674b032503e6da2d72ab5174dd4d")
    assert_true(
        chain_hash(genesis(), _line(Optional[String]("c"), "a", "b", ""))
        != chain_hash(genesis(), _line(Optional[String](""), "ab", "c", ""))
    )


# Proves: the details of the lines are JSON objects with these exact keys and values, the reason's quotes escaped, an API token named
# last when there is one, a revocation by operator and by serial each its own, and a refusal's line holds its token only.
# Catches: a reason that breaks out of its string, and a line that names a secret.
def test_the_details_are_json_objects_with_the_reason_escaped() raises:
    assert_equal(
        signed_detail(7, _issue("alice", "node-07", 60, Optional[String]()), AT + 60),
        '{"serial":7,"key_fingerprint":"SHA256:abc","expires_unix":1800000060,"reason":"a \\"quoted\\" reason"}',
    )
    assert_equal(
        signed_detail(7, _issue("alice", "node-07", 60, Optional[String]("alice-bot")), AT + 60),
        '{"serial":7,"key_fingerprint":"SHA256:abc","expires_unix":1800000060,"reason":"a \\"quoted\\" reason","api_token":"alice-bot"}',
    )
    assert_equal(revoke_detail(Revocation.of_operator("alice"), 2), '{"operator":"alice","revoked":2}')
    assert_equal(revoke_detail(Revocation.of_serial(9), 0), '{"serial":9,"revoked":0}')
    assert_equal(revoke_subject(Revocation.of_operator("alice")), "alice")
    assert_equal(revoke_subject(Revocation.of_serial(9)), "9")
    assert_equal(denied_detail("not_permitted"), '{"why":"not_permitted"}')


# Proves: the memory ledger numbers certificates 1, 2, stamps each with its clock, records the certificate and its line together, and
# chains each line to the one before it, the first to 32 zero bytes; AnyLedger over it does the same.
# Catches: a serial that repeats and a line that is not chained.
def test_the_memory_ledger_records_a_certificate_with_its_line_and_chains_the_lines() raises:
    case_issue_records_the_certificate_and_chains_its_line(MemoryProbe(False))
    case_issue_records_the_certificate_and_chains_its_line(MemoryProbe(True))


# Proves: a revocation counts what is newly revoked (by operator and by serial), leaves an expired or revoked certificate out, writes
# its line each time, and refuses a name no certificate was made for.
# Catches: a count that includes what was revoked already.
def test_the_memory_ledger_revokes_what_is_not_expired_or_revoked_and_counts_it() raises:
    case_a_revoke_counts_what_is_newly_revoked_and_says_so(MemoryProbe(False))
    case_a_revoke_counts_what_is_newly_revoked_and_says_so(MemoryProbe(True))


# Proves: a refusal is a line of the chain, and a ledger that cannot write records nothing and is read as unread.
# Catches: a certificate made while its line could not be written.
def test_a_refused_call_is_a_line_and_a_ledger_that_cannot_write_records_nothing() raises:
    case_a_refusal_is_a_line_of_the_chain(MemoryProbe(False))
    case_a_refusal_is_a_line_of_the_chain(MemoryProbe(True))
    case_a_ledger_that_cannot_write_records_nothing(MemoryProbe(False))
    case_a_ledger_that_cannot_write_records_nothing(MemoryProbe(True))


# Proves: the list is the revoked certificates of the host, ascending, and keeps a serial through the second its certificate expires
# and drops it after.
# Catches: a boundary one second early or late, and another host's serials.
def test_the_memory_ledger_lists_the_revoked_unexpired_serials_of_one_host() raises:
    case_the_revoked_serials_are_the_unexpired_ones_of_the_host(MemoryProbe(False))
    case_the_revoked_serials_are_the_unexpired_ones_of_the_host(MemoryProbe(True))


# Proves: a string is escaped in a detail as `serde_json` escapes it: the quote and the backslash with a backslash, the controls with a
# short escape where they have one and `\\u00xx` in lower case where not, and nothing else: not `/`, not DEL, not a byte of UTF-8.
# Catches: a detail the Rust reads back as another text, and so a chain hash that differs from the Rust's for the same row.
def test_a_json_string_is_escaped_as_serde_json_escapes_it() raises:
    assert_equal(json_string('a"b\\c'), '"a\\"b\\\\c"')
    var controls = String("\n") + chr(13) + chr(9) + chr(8) + chr(12) + chr(1) + chr(31)
    assert_equal(json_string(controls), '"\\n\\r\\t\\b\\f\\u0001\\u001f"')
    var plain = String("/") + chr(127) + "caf\u00e9"
    assert_equal(json_string(plain), '"' + plain + '"')
    assert_equal(json_string(""), '""')


# Proves: a ledger error says what happened: no certificate for a revocation's name, the ledger not written with the database's
# reason, the ledger not read with it.
# Catches: an error text that hides the database's reason from the log.
def test_a_ledger_error_says_what_happened() raises:
    assert_equal(String(LedgerError.unknown_cert()), "no certificate was made for it")
    assert_equal(String(LedgerError.unwritten("down")), "the ledger could not be written: down")
    assert_equal(String(LedgerError.unread("down")), "the ledger could not be read: down")
    assert_equal(String(Revocation.of_serial(9)), "serial 9")
    assert_equal(String(Revocation.of_operator("alice")), "operator alice")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
