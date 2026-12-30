# =============================================================================
# testing_keys.mojo -- public keys for the tests of the operator keys, made at run time.
# =============================================================================
#
# The port of `key` of crates/hostkeeper-daemon/src/key_fixture_tests.rs: the SSH string of the key type, then bytes a test
# picks, as `ssh-keygen` lays a blob out. No real key material is kept; the keys are no one's.
#
# Deviations from the Rust:
#   * Only `key` is ported (the rest of that file's tests are the ones of the modules that use it).
#   * `fill` is an `Int` (the Rust `u8`); its low byte is the blob's fill.
# =============================================================================

from encoding import base64_encode


def key(fill: Int, comment: String) -> String:
    """An ed25519 public key whose blob is 32 bytes of `fill`, with `comment` after it (none when it is empty)."""
    var kind = String("ssh-ed25519")
    var bytes = List[UInt8]()
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(11)
    var name = kind.as_bytes()
    for i in range(len(name)):
        bytes.append(name[i])
    bytes.append(0)
    bytes.append(0)
    bytes.append(0)
    bytes.append(32)
    for _ in range(32):
        bytes.append(UInt8(fill & 0xFF))
    var blob = base64_encode(Span(bytes))
    if comment == "":
        return kind + " " + blob
    return kind + " " + blob + " " + comment
