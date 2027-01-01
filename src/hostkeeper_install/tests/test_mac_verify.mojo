# =============================================================================
# test_mac_verify.mojo -- what the macOS checks of a package's files answer, and the words of a check that could not be made.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/mac_verify.rs, which has no test of its own in the Rust: its `Display` texts and
# its three verdicts, and a `MacVerify` implementation a test gives.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.mac_verify import MacVerify, SignatureVerdict, VerifyIoError


struct _Scripted(Copyable, MacVerify, Movable):
    """A `MacVerify` that answers what its fields say."""

    var quarantined: Bool
    var verdict: SignatureVerdict
    var broken: Bool

    def __init__(out self, quarantined: Bool, verdict: SignatureVerdict, broken: Bool):
        self.quarantined = quarantined
        self.verdict = verdict.copy()
        self.broken = broken

    def quarantine(self, path: String) raises VerifyIoError -> Bool:
        if self.broken:
            raise VerifyIoError.spawn("xattr", "no such file")
        return self.quarantined

    def signature(self, binary: String) raises VerifyIoError -> SignatureVerdict:
        if self.broken:
            raise VerifyIoError.unfinished("codesign", "it ran out of time")
        return self.verdict.copy()


def _quarantine[V: MacVerify](verify: V, path: String) raises VerifyIoError -> Bool:
    return verify.quarantine(path)


def _signature[V: MacVerify](verify: V, path: String) raises VerifyIoError -> SignatureVerdict:
    return verify.signature(path)


# Proves a check that could not be made says which tool and why. Catches a report that hides the tool or the reason.
def test_a_check_that_could_not_be_made_says_which_tool_and_why() raises:
    assert_equal(String(VerifyIoError.spawn("xattr", "no such file")), "xattr could not be run: no such file")
    assert_equal(String(VerifyIoError.unfinished("codesign", "it ran out of time")), "codesign did not finish: it ran out of time")
    assert_true(VerifyIoError.spawn("a", "b") != VerifyIoError.unfinished("a", "b"))
    assert_true(VerifyIoError.spawn("a", "b") == VerifyIoError.spawn("a", "b"))


# Proves the three verdicts differ and an invalid one carries the tool's words. Catches an invalid signature read as unsigned, or
# its note lost.
def test_the_three_verdicts_differ_and_an_invalid_one_carries_the_tools_words() raises:
    assert_true(SignatureVerdict.valid() != SignatureVerdict.unsigned())
    assert_true(SignatureVerdict.invalid("a") != SignatureVerdict.invalid("b"))
    assert_true(SignatureVerdict.invalid("a") == SignatureVerdict.invalid("a"))
    assert_equal(String(SignatureVerdict.valid()), "Valid")
    assert_equal(String(SignatureVerdict.unsigned()), "Unsigned")
    assert_equal(String(SignatureVerdict.invalid("bad seal")), 'Invalid { note: "bad seal" }')


# Proves a MacVerify answers through the port, and a check that cannot be made raises its error. Catches a port whose answers or
# failures do not reach its caller.
def test_a_mac_verify_answers_through_the_port_and_raises_its_error() raises:
    var good = _Scripted(True, SignatureVerdict.invalid("bad seal"), False)
    assert_true(_quarantine(good.copy(), "/a"))
    assert_true(_signature(good.copy(), "/b") == SignatureVerdict.invalid("bad seal"))
    var bad = _Scripted(False, SignatureVerdict.valid(), True)
    var failed = False
    try:
        _ = _quarantine(bad.copy(), "/a")
    except e:
        failed = True
        assert_equal(String(e), "xattr could not be run: no such file")
    assert_true(failed)
    failed = False
    try:
        _ = _signature(bad.copy(), "/b")
    except e:
        failed = True
        assert_equal(String(e), "codesign did not finish: it ran out of time")
    assert_true(failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
