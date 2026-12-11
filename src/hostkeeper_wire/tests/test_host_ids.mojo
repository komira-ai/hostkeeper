# =============================================================================
# test_host_ids.mojo -- a host id: a DNS label, the first rule it breaks, and
# its order.
# =============================================================================
#
# The port of the host-id tests of crates/hostkeeper-wire/src/names.rs. A host
# id is `^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$`: the certificate's one DNS name.
# The rules are checked in the Rust order: empty, too long, a character, an
# edge; a refusal names the first one broken.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_wire import HostId, HostIdError


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _error(text: String) raises -> HostIdError:
    """The error `text` is refused with; raises when it is a host id."""
    var caught = Optional[HostIdError]()
    try:
        _ = HostId.parse(text)
    except e:
        caught = Optional[HostIdError](e)
    if not caught:
        raise Error(String("read as a host id: ") + text)
    return caught.take()


def test_host_ids_are_dns_labels() raises:
    # The shortest, the longest (63 bytes), digits first, hyphens inside.
    # Catches a host id the certificate's DNS name would disagree about.
    var good = List[String]()
    good.append("a")
    good.append("node-02")
    good.append("0")
    good.append("a-b-c")
    good.append("m1")
    good.append(_repeat("a", 63))
    good.append(String("a") + _repeat("-", 61) + "b")
    for i in range(len(good)):
        var id = HostId.parse(good[i])
        assert_equal(id.as_str(), good[i])
        assert_equal(String(id), good[i])
    assert_equal(HostId.MAX_LEN, 63)


def test_each_refusal_is_the_first_rule_broken() raises:
    # Catches a rule dropped, the length bound moved by one, and the rules
    # checked in another order (64 bytes of `-` is too long, not an edge).
    assert_true(_error("") == HostIdError.EMPTY)
    assert_true(_error(_repeat("a", 64)) == HostIdError.TOO_LONG)
    assert_true(_error(_repeat("-", 64)) == HostIdError.TOO_LONG)
    assert_true(_error("Node") == HostIdError.CHARACTER)
    assert_true(_error("node_02") == HostIdError.CHARACTER)
    assert_true(_error("node.02") == HostIdError.CHARACTER)
    assert_true(_error(String("n") + String(chr(0xF6)) + "de") == HostIdError.CHARACTER)
    assert_true(_error("node 02") == HostIdError.CHARACTER)
    # A bad character beside a bad edge: the character is named.
    assert_true(_error("-Node") == HostIdError.CHARACTER)
    assert_true(_error("-node") == HostIdError.EDGE)
    assert_true(_error("node-") == HostIdError.EDGE)
    assert_true(_error("-") == HostIdError.EDGE)


def test_every_host_id_error_says_what_is_wrong() raises:
    # The messages, word for word, as the Rust errors display them. Catches an
    # error that reads as nothing, or still says "node id".
    assert_equal(String(HostIdError.EMPTY), "a host id is empty")
    assert_equal(String(HostIdError.TOO_LONG), "a host id is longer than 63 characters")
    assert_equal(String(HostIdError.CHARACTER), "a host id has a character outside a-z, 0-9 and -")
    assert_equal(String(HostIdError.EDGE), "a host id starts or ends with -")
    var message = String()
    try:
        _ = HostId.parse("")
    except e:
        message = String(e)
    assert_equal(message, "a host id is empty")


def test_the_errors_are_four_and_distinct() raises:
    # Catches two refusals that compare equal, so a caller could not tell them
    # apart.
    var errors = List[HostIdError]()
    errors.append(HostIdError.EMPTY)
    errors.append(HostIdError.TOO_LONG)
    errors.append(HostIdError.CHARACTER)
    errors.append(HostIdError.EDGE)
    for i in range(len(errors)):
        for j in range(len(errors)):
            assert_equal(errors[i] == errors[j], i == j)
            assert_equal(errors[i] != errors[j], i != j)


def test_host_ids_order_by_their_text() raises:
    # Catches host ids ordered or compared by anything but their text.
    var h1 = HostId.parse("h1")
    var h2 = HostId.parse("h2")
    assert_true(h1 < h2)
    assert_false(h2 < h1)
    assert_false(h1 < h1)
    assert_true(h1 <= h1)
    assert_true(h2 > h1)
    assert_true(h2 >= h2)
    assert_true(h1.copy() == h1)
    assert_true(h1 != h2)
    assert_false(h1 == h2)


def main() raises:
    test_host_ids_are_dns_labels()
    test_each_refusal_is_the_first_rule_broken()
    test_every_host_id_error_says_what_is_wrong()
    test_the_errors_are_four_and_distinct()
    test_host_ids_order_by_their_text()
    print("test_host_ids: PASS")
