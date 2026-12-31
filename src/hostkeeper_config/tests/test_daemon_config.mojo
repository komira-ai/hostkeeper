# =============================================================================
# test_daemon_config.mojo -- the daemon config's format (design section 4.1):
# what it reads, its defaults, the additive-only growth of its format (B8), the
# glob a signer's refs are matched with, and the bounds' accepted edges.
# =============================================================================
#
# The port of the loading tests of crates/hostkeeper-config/tests/daemon.rs.
# Every refusal of that file is in test_daemon_refusals.mojo. The six tests of
# daemon.rs that read a file (file_not_owned_by_trusted_uid_is_refused,
# group_writable_file_is_refused, other_writable_file_is_refused,
# symlinked_file_is_refused, fifo_is_refused_without_blocking,
# a_file_that_is_not_text_or_is_missing_is_refused) wait for DaemonConfig.load,
# which waits for komira's trusted open (K57).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true, assert_false

from hostkeeper_config import (
    Bounds,
    ConfigError,
    DaemonConfig,
    IpAddr,
    MIN_FETCH_BYTES_PER_SEC,
    SerialConsole,
    TrustedSigners,
    ref_matches,
)

comptime CA = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"

# The example of design section 4.1, with a real digest in place of its placeholder.
comptime EXAMPLE = """coordinator     = "https://coordinator.example:8443"
ca_sha256       = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
release_channel = "https://releases.example"

[trusted_signers]          # one org-level entry; no per-service pins
organisation = "komira-ai"
workflow     = ".github/workflows/release.yml"
refs         = ["refs/tags/*"]
hosted_runner = true

[bounds]
max_package_bytes      = 536870912
max_unpacked_bytes     = 2147483648
max_entries            = 20000
fetch_timeout_secs     = 2100   # total fetch bound
attestation_timeout_secs = 60
force_start_secs       = 60
"""


def _slice(text: String, start: Int, end: Int) -> String:
    return String(text[byte=start:end])


def _from(text: String, start: Int) -> String:
    return String(text[byte=start:text.byte_length()])


def _repeat(text: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += text
    return out^


def _with(frm: String, to: String) raises -> String:
    """EXAMPLE with `frm` written as `to`. Raises when `frm` is not in it, so a case cannot pass by changing nothing."""
    var example = String(EXAMPLE)
    var at = example.find(frm).or_else(-1)
    if at < 0:
        raise Error(String(frm) + " is not in the example")
    return _slice(example, 0, at) + to + _from(example, at + frm.byte_length())


def _refusal(text: String) raises -> ConfigError:
    """The error `text` is refused with; raises when it is taken as a config."""
    var caught = Optional[ConfigError]()
    try:
        _ = DaemonConfig.parse(text)
    except e:
        caught = Optional[ConfigError](e)
    if not caught:
        raise Error(String("the text was taken: ") + text)
    return caught.take()


def _load(text: String) raises -> DaemonConfig:
    """The config of `text`; raises with the refusal's text when it is refused."""
    try:
        return DaemonConfig.parse(text)
    except e:
        raise Error(String("refused: ") + String(e))


def _bounds_refusal(bounds: Bounds) raises -> ConfigError:
    var caught = Optional[ConfigError]()
    try:
        bounds.check()
    except e:
        caught = Optional[ConfigError](e)
    if not caught:
        raise Error("the bounds were taken")
    return caught.take()


def _bounds_accepted(bounds: Bounds) raises:
    try:
        bounds.check()
    except e:
        raise Error(String("refused: ") + String(e))


def _assert_invalid(text: String, key: String, why: String) raises:
    """`text` is refused as an invalid value of `key`, for `why`, with this exact message."""
    var e = _refusal(text)
    assert_equal(e.kind, ConfigError.INVALID)
    assert_equal(e.key, key)
    assert_equal(e.why, why)
    assert_equal(String(e), String("the daemon config's ") + key + " " + why)


def _assert_unknown(text: String, table: String, key: String) raises:
    """`text` is refused as the unknown `key` of `table` (empty for the top level), with this exact message."""
    var e = _refusal(text)
    assert_equal(e.kind, ConfigError.UNKNOWN_KEY)
    assert_equal(e.table, table)
    assert_equal(e.key, key)
    assert_equal(
        String(e),
        String('the daemon config has the unknown key "') + key + '" in the table "' + table + '"',
    )


def _fetch(max_package_bytes: UInt64, fetch_timeout_secs: UInt64) -> Bounds:
    """The bounds of the example, with `max_package_bytes` and `fetch_timeout_secs` set and the unpacked bound at its largest."""
    var bounds = Bounds()
    bounds.max_package_bytes = max_package_bytes
    bounds.max_unpacked_bytes = UInt64.max
    bounds.fetch_timeout_secs = fetch_timeout_secs
    return bounds^


def _line_starting(prefix: String) raises -> String:
    var lines = String(EXAMPLE).split("\n")
    for i in range(len(lines)):
        if String(lines[i]).startswith(prefix):
            return String(lines[i])
    raise Error(String("no line of the example starts with ") + prefix)


def _line_number_of(prefix: String) raises -> Int:
    """The 1-based line of the example that starts with `prefix`."""
    var lines = String(EXAMPLE).split("\n")
    for i in range(len(lines)):
        if String(lines[i]).startswith(prefix):
            return i + 1
    raise Error(String("no line of the example starts with ") + prefix)


def _without_lines_starting(prefix: String) -> String:
    """EXAMPLE without its lines that start with `prefix`."""
    var out = String()
    var lines = String(EXAMPLE).split("\n")
    # the last element is the empty text after the final newline
    for i in range(len(lines) - 1):
        if not String(lines[i]).startswith(prefix):
            out += String(lines[i]) + "\n"
    return out^


def _strs2(a: String, b: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    out.append(b)
    return out^


# B8, previous release on new data: the daemon config as the previous release's
# loader required it (with `release_channel`) loads with this loader, and every
# other field is what it was. Catches a loader that stops accepting the key.
def test_a_config_the_previous_release_required_to_carry_release_channel_still_loads() raises:
    var config = _load(EXAMPLE)
    assert_equal(config.release_channel.value().as_str(), "https://releases.example")
    assert_equal(config.ca_sha256.as_str(), CA)


# B8, new release on the data the next release writes: a config with no
# `release_channel` loads and equals the previous release's config in every
# other field. Catches a loader that requires the key, or one that changes
# another field with it.
def test_a_config_without_release_channel_loads_and_differs_only_in_that_field() raises:
    var without = _without_lines_starting("release_channel")
    assert_false(without.find("release_channel").or_else(-1) >= 0)
    var new = _load(without)
    var old = _load(EXAMPLE)
    assert_false(Bool(new.release_channel))
    var changed = new.copy()
    changed.release_channel = old.release_channel.copy()
    assert_true(changed == old)


# A config that leaves `keep_awake` out keeps a Mac awake: the key defaults to
# true. Catches a default of false, which would let a Mac sleep after an update
# of its config.
def test_keep_awake_defaults_to_on() raises:
    assert_false(String(EXAMPLE).find("keep_awake").or_else(-1) >= 0)
    assert_true(_load(EXAMPLE).keep_awake)


# `keep_awake = false` and `keep_awake = true` are read as written and nothing
# else of the config changes with them. Catches a flag that is ignored or that
# moves another field.
def test_keep_awake_is_read_as_written() raises:
    var off = _load(String("keep_awake = false\n") + EXAMPLE)
    var on = _load(String("keep_awake = true\n") + EXAMPLE)
    assert_false(off.keep_awake)
    assert_true(on.keep_awake)
    var flipped = off.copy()
    flipped.keep_awake = True
    assert_true(flipped == on)


# A config that leaves `serial_console` out names no port, so a daemon of a
# config written for an earlier release writes nothing of the serial console
# baseline. Catches a default port.
def test_serial_console_is_absent_by_default() raises:
    assert_false(String(EXAMPLE).find("serial_console").or_else(-1) >= 0)
    assert_false(Bool(_load(EXAMPLE).serial_console))


# `serial_console = "ttyS1"` is read as that port and nothing else of the
# config changes. Catches a port read wrongly or a field changed with it.
def test_serial_console_is_read_as_written() raises:
    var config = _load(String('serial_console = "ttyS1"\n') + EXAMPLE)
    assert_equal(config.serial_console.value().as_str(), "ttyS1")
    var cleared = config.copy()
    cleared.serial_console = Optional[SerialConsole]()
    assert_true(cleared == _load(EXAMPLE))


# A config that leaves `coordinator_ip` out gives the coordinator no address
# beside its name. Catches a default address.
def test_coordinator_ip_is_absent_by_default() raises:
    assert_false(String(EXAMPLE).find("coordinator_ip").or_else(-1) >= 0)
    assert_false(Bool(_load(EXAMPLE).coordinator_ip))


# `coordinator_ip` is read as the address it writes, IPv4 or IPv6 without
# brackets, and nothing else of the config changes: the coordinator's URL stays
# as it is. Catches an address parsed wrongly, or one that rewrites the URL.
def test_coordinator_ip_is_read_as_written() raises:
    var values = List[String]()
    var addresses = List[IpAddr]()
    values.append("192.0.2.10")
    addresses.append(IpAddr.v4(192, 0, 2, 10))
    values.append("2001:db8::10")
    var segments = List[UInt16]()
    segments.append(0x2001)
    segments.append(0xDB8)
    for _ in range(5):
        segments.append(0)
    segments.append(0x10)
    addresses.append(IpAddr.v6(segments^))
    for i in range(len(values)):
        var config = _load(String('coordinator_ip = "') + values[i] + '"\n' + EXAMPLE)
        assert_true(config.coordinator_ip.value() == addresses[i])
        var cleared = config.copy()
        cleared.coordinator_ip = Optional[IpAddr]()
        assert_true(cleared == _load(EXAMPLE))


# Catches a renamed key or a changed default: the example parses and every
# field is its value.
def test_design_example_loads_with_every_value() raises:
    var config = _load(EXAMPLE)
    assert_equal(config.coordinator.as_str(), "https://coordinator.example:8443")
    assert_equal(config.ca_sha256.as_str(), CA)
    assert_equal(config.release_channel.value().as_str(), "https://releases.example")
    var refs: List[String] = ["refs/tags/*"]
    assert_true(
        config.trusted_signers
        == TrustedSigners(
            organisation="komira-ai",
            workflow=".github/workflows/release.yml",
            refs=refs^,
            hosted_runner=True,
        )
    )
    assert_true(
        config.bounds
        == Bounds(
            max_package_bytes=536870912,
            max_unpacked_bytes=2147483648,
            max_entries=20000,
            fetch_timeout_secs=2100,
            attestation_timeout_secs=60,
            force_start_secs=60,
            force_settle_secs=15,
        )
    )
    assert_true(config.bounds == Bounds())
    var other = _with("hosted_runner = true", "hosted_runner = false")
    assert_false(_load(other).trusted_signers.hosted_runner)


# Catches a default that differs from the design's example, or a partial
# `[bounds]` that drops the defaults of the keys it leaves out.
def test_bounds_defaults_apply_when_bounds_table_absent() raises:
    var example = String(EXAMPLE)
    var start = example.find("[bounds]").or_else(-1)
    assert_true(start >= 0)
    var head = _slice(example, 0, start)
    var config = _load(head)
    assert_true(config.bounds == Bounds())
    var partial = _load(head + "[bounds]\nmax_entries = 7\n")
    var expected = Bounds()
    expected.max_entries = 7
    assert_true(partial.bounds == expected)


# Catches an off-by-one or a wrong rate in the fetch rule: a package of exactly
# 256 KiB per second of the timeout is accepted, in the check and in a text.
def test_fetch_bound_exactly_at_256_kib_per_second_is_accepted() raises:
    assert_equal(MIN_FETCH_BYTES_PER_SEC, UInt64(256 * 1024))
    var seconds: List[UInt64] = [1, 2100, 3600]
    for i in range(len(seconds)):
        _bounds_accepted(_fetch(seconds[i] * 262144, seconds[i]))
    var text = _with("fetch_timeout_secs     = 2100", "fetch_timeout_secs = 2048")
    var config = _load(text)
    assert_equal(config.bounds.fetch_timeout_secs, UInt64(2048))


# B8: `force_settle_secs` is an optional bound. A config without it (every
# config of an earlier release, and the generated ones) loads with 15; one that
# gives it reads it; 0 is refused, naming it. Catches a settle bound that is
# required, ignored, or allowed to be 0 (a force that watches nothing).
def test_force_settle_secs_is_optional_defaults_to_15_and_is_not_0() raises:
    var config = _load(EXAMPLE)
    assert_equal(config.bounds.force_settle_secs, UInt64(15))
    var given = _load(String(EXAMPLE) + "force_settle_secs = 30\n")
    assert_equal(given.bounds.force_settle_secs, UInt64(30))
    assert_equal(given.bounds.force_start_secs, UInt64(60))
    var zero = _refusal(String(EXAMPLE) + "force_settle_secs = 0\n")
    assert_equal(zero.kind, ConfigError.INVALID)
    assert_equal(zero.key, "bounds.force_settle_secs")
    assert_equal(
        String(zero),
        "the daemon config's bounds.force_settle_secs is 0; every bound is from 1 up",
    )


def _row(mut patterns: List[String], mut texts: List[String], mut wants: List[Bool], pattern: String, text: String, want: Bool):
    patterns.append(pattern)
    texts.append(text)
    wants.append(want)


# The glob table: `*` stays within one component, matches any run including
# none, backtracks, and everything else is literal. Catches a `*` that crosses a
# `/`, a missing backtrack and a leftover pattern accepted.
def test_ref_matches_follows_the_glob_rules() raises:
    var patterns = List[String]()
    var texts = List[String]()
    var wants = List[Bool]()

    _row(patterns, texts, wants, "refs/tags/*", "refs/tags/v1.2.3", True)
    _row(patterns, texts, wants, "refs/tags/*", "refs/tags", False)
    _row(patterns, texts, wants, "refs/tags/*", "refs/tags/a/b", False)
    _row(patterns, texts, wants, "refs/tags/*", "refs/heads/main", False)
    _row(patterns, texts, wants, "refs/tags/v*.3", "refs/tags/v1.2.3", True)
    _row(patterns, texts, wants, "refs/tags/v*.3", "refs/tags/v1.2.4", False)
    _row(patterns, texts, wants, "refs/heads/main", "refs/heads/main", True)
    _row(patterns, texts, wants, "refs/heads/main", "refs/heads/mainx", False)
    _row(patterns, texts, wants, "a", "b", False)
    _row(patterns, texts, wants, "a", "", False)
    _row(patterns, texts, wants, "ab", "a", False)
    _row(patterns, texts, wants, "a", "ab", False)
    _row(patterns, texts, wants, "", "", True)
    _row(patterns, texts, wants, "*", "", True)
    _row(patterns, texts, wants, "*a", "b", False)
    _row(patterns, texts, wants, "a*", "a", True)
    _row(patterns, texts, wants, "**", "x", True)
    _row(patterns, texts, wants, "a*b*c", "axxbyyc", True)
    _row(patterns, texts, wants, "a*b*c", "axxbyy", False)
    _row(patterns, texts, wants, "*.yml", "x.yml.yml", True)
    _row(patterns, texts, wants, "refs/*/x", "refs/y/x", True)
    _row(patterns, texts, wants, "refs/*", "refs/", True)
    _row(patterns, texts, wants, "refs//x", "refs//x", True)
    for i in range(len(patterns)):
        assert_equal(ref_matches(patterns[i], texts[i]), wants[i], patterns[i] + " against " + texts[i])


# A signer allows a ref when any one of its globs matches it, and no other.
# Catches a check of the first glob only, or of all of them at once.
def test_a_signer_allows_a_ref_any_of_its_globs_matches() raises:
    var signers = TrustedSigners(
        organisation="komira-ai",
        workflow=".github/workflows/release.yml",
        refs=_strs2("refs/heads/main", "refs/tags/v*"),
        hosted_runner=True,
    )
    assert_true(signers.allows_ref("refs/heads/main"))
    assert_true(signers.allows_ref("refs/tags/v1.2.3"))
    assert_false(signers.allows_ref("refs/heads/dev"))
    assert_false(signers.allows_ref("refs/tags/1.2.3"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
