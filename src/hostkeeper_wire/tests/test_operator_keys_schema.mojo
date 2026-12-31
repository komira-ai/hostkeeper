# =============================================================================
# test_operator_keys_schema.mojo -- the bounds of the operator keys are the
# schema's.
# =============================================================================
#
# The port of `the_bounds_are_the_schemas` of
# crates/hostkeeper-wire/src/operator_keys_tests.rs. It reads agent.proto, which
# BUCK stages in the test's directory as schema/agent.proto.
# =============================================================================

from std.testing import assert_true

from hostkeeper_wire.operator_keys import MAX_KEYS, MAX_KEY_BYTES


def _comments(path: String) raises -> String:
    """The `//` comment lines of the file `path`, each without its slashes and trimmed, joined with one space."""
    var text: String
    with open(path, "r") as f:
        text = f.read()
    var out = String()
    var first = True
    for line in text.split("\n"):
        var trimmed = String(String(line).strip())
        if trimmed.startswith("//"):
            if not first:
                out += " "
            first = False
            out += String(String(trimmed[byte=2 : trimmed.byte_length()]).strip())
    return out^


def test_the_bounds_are_the_schemas() raises:
    # The bounds of this rule are the ones the schema's comments give. Catches a bound that differs (a set of 128 keys
    # where agent.proto says 64), so that a coordinator sends what a daemon refuses.
    var comments = _comments("schema/agent.proto")
    var one = "The keys, 0 to " + String(MAX_KEYS) + ", each one line"
    var two = "at most " + String(MAX_KEY_BYTES) + " bytes, none twice"
    assert_true(comments.find(one).or_else(-1) >= 0)
    assert_true(comments.find(two).or_else(-1) >= 0)


def main() raises:
    test_the_bounds_are_the_schemas()
    print("test_operator_keys_schema: PASS")
