# =============================================================================
# test_daemon_refusals.mojo -- every refusal of the daemon config, by its kind
# and its full text.
# =============================================================================
#
# The port of the refusing tests of crates/hostkeeper-config/tests/daemon.rs.
# Each refusal asserts the error's `kind` and its whole message by equality; the
# syntax error asserts its kind, its line and the start of its text (the rest is
# the toml reader's own message). The tests of daemon.rs that read a file wait
# for DaemonConfig.load (komira's trusted open, K57); see test_daemon_config.mojo.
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


comptime WHITE_SPACE = "is not 1 to 256 printable characters without white space"
comptime SHA_WHY = "is not a SHA-256 of 64 hex digits"
comptime NOT_HTTPS = "is not an https:// URL"
comptime NO_SCHEME = "has no `://`"
comptime HOST_WHY = "has no host, or a host outside letters, digits, `.`, `-` and an IPv6 literal"
comptime PORT_WHY = "has a port that is not 1 to 65535"
comptime PATH_WHY = "has a path outside the characters of a URL path or a `%` without two hex digits, or a query or fragment"


def _assert_syntax(text: String, line: Int) raises:
    """`text` is refused as not TOML, at `line`, with the message `the daemon config is not TOML: line N: ` first."""
    var e = _refusal(text)
    assert_equal(e.kind, ConfigError.SYNTAX)
    assert_equal(e.line, line)
    var prefix = String("the daemon config is not TOML: line ") + String(line) + ": "
    assert_true(String(e).startswith(prefix))
    assert_equal(String(e), prefix + e.message)


# Proves a text that is not TOML is refused with the whole text: the prefix, the
# line, and komira toml's own message for a key defined twice. Catches a change of
# the TOML reader's message, or a column or a second prefix written into the
# refusal, passing unseen.
def test_a_key_defined_twice_is_refused_with_the_toml_readers_message() raises:
    var e = _refusal("a = 1\na = 2\n")
    assert_equal(e.kind, ConfigError.SYNTAX)
    assert_equal(e.line, 2)
    assert_equal(String(e), 'the daemon config is not TOML: line 2: "a" is defined twice')


def _assert_url_refusals(frm: String, key: String, urls: List[String], whys: List[String]) raises:
    """Each URL, written in place of `frm`, is refused as an invalid `key` for its reason."""
    for i in range(len(urls)):
        _assert_invalid(_with(frm, urls[i]), key, whys[i])


def _add(mut urls: List[String], mut whys: List[String], url: String, why: String):
    urls.append(url)
    whys.append(why)


# A `release_channel` that is present is still checked: a wrong type is refused
# with its name. Catches a present key that is read without its type checked.
def test_a_release_channel_of_the_wrong_type_is_refused_by_name() raises:
    var text = _with('release_channel = "https://releases.example"', "release_channel = 1")
    _assert_invalid(text, "release_channel", "is an integer, not a string")


# A `keep_awake` that is not a boolean is refused by its name. Catches a flag
# read as true whatever it holds.
def test_a_keep_awake_of_the_wrong_type_is_refused_by_name() raises:
    var text = String('keep_awake = "no"\n') + EXAMPLE
    _assert_invalid(text, "keep_awake", "is a string, not a boolean")


# Catches a port the baseline could not name being taken: a value that is not a
# port, or not a string, is refused by the key's name, with the port's rule as
# the reason.
def test_a_serial_console_that_is_not_a_port_is_refused_by_name() raises:
    var rule = "is not ttyS<n> or ttyAMA<n>, with n from 0 to 99"
    var values: List[String] = ['"ttyS01"', '"ttyUSB0"', '""', '"COM2"']
    for i in range(len(values)):
        _assert_invalid(String("serial_console = ") + values[i] + "\n" + EXAMPLE, "serial_console", rule)
    _assert_invalid(String("serial_console = 1\n") + EXAMPLE, "serial_console", "is an integer, not a string")


# Catches an address the daemon could not dial being taken: a name, a bracketed
# address, an address with a port, an address with a part over 255, an empty
# string or a value that is not a string is refused by the key's name, and the
# reason says what the key holds.
def test_a_coordinator_ip_that_is_not_an_address_is_refused_by_name() raises:
    var rule = "is not an IPv4 or IPv6 address"
    var values: List[String] = [
        '"coordinator.example"',
        '"[2001:db8::10]"',
        '"192.0.2.10:8443"',
        '""',
        '"192.0.2.300"',
    ]
    for i in range(len(values)):
        _assert_invalid(String("coordinator_ip = ") + values[i] + "\n" + EXAMPLE, "coordinator_ip", rule)
    _assert_invalid(String("coordinator_ip = 1\n") + EXAMPLE, "coordinator_ip", "is an integer, not a string")


# Catches a table that ignores a key it does not know: an extra key at the top
# level, in `[trusted_signers]` and in `[bounds]` is an unknown key naming the
# key and its table.
def test_unknown_key_is_refused_naming_it_in_every_table() raises:
    _assert_unknown(String("extra = 1\n") + EXAMPLE, "", "extra")
    var signers = _with("hosted_runner = true", 'hosted_runner = true\nrepository = "x/y"')
    _assert_unknown(signers, "trusted_signers", "repository")
    var bounds = _with("force_start_secs       = 60", "force_start_secs = 60\nmax_files = 3")
    _assert_unknown(bounds, "bounds", "max_files")
    _assert_unknown(String(EXAMPLE) + "\n[extras]\nx = 1\n", "", "extras")
    var e = _refusal(bounds)
    assert_equal(
        String(e),
        'the daemon config has the unknown key "max_files" in the table "bounds"',
    )


# Catches the declaration format surviving: `user`, `capabilities` and
# `services` at the top level are unknown keys.
def test_old_declaration_keys_are_refused() raises:
    var lines: List[String] = ['user = "root"', 'capabilities = ["CAP_NET_ADMIN"]', 'services = ["tierstore"]']
    var keys: List[String] = ["user", "capabilities", "services"]
    for i in range(len(lines)):
        _assert_unknown(lines[i] + "\n" + EXAMPLE, "", keys[i])


# Catches an unsigned mode: a config with no `[trusted_signers]` is refused,
# naming it; so is one where it is not a table.
def test_missing_trusted_signers_is_refused() raises:
    var example = String(EXAMPLE)
    var start = example.find("[trusted_signers]").or_else(-1)
    var end = example.find("[bounds]").or_else(-1)
    assert_true(start >= 0 and end > start)
    var text = _slice(example, 0, start) + _from(example, end)
    _assert_invalid(text, "trusted_signers", "is missing; there is no unsigned mode")
    var not_a_table = text.replace(
        'release_channel = "https://releases.example"',
        'release_channel = "https://releases.example"\ntrusted_signers = 1',
    )
    assert_true(not_a_table != text)
    _assert_invalid(not_a_table, "trusted_signers", "is an integer, not a table")


# Catches a required key that defaults silently: each one, left out, is refused
# with its dotted name; and a key of the wrong type is refused with its name
# and its type too.
def test_missing_required_key_names_the_key() raises:
    var lines: List[String] = [
        'coordinator     = "https://coordinator.example:8443"',
        'ca_sha256       = "',
        'organisation = "komira-ai"',
        'workflow     = ".github/workflows/release.yml"',
        'refs         = ["refs/tags/*"]',
        "hosted_runner = true",
    ]
    var keys: List[String] = [
        "coordinator",
        "ca_sha256",
        "trusted_signers.organisation",
        "trusted_signers.workflow",
        "trusted_signers.refs",
        "trusted_signers.hosted_runner",
    ]
    for i in range(len(lines)):
        var text = _without_lines_starting(lines[i])
        assert_true(text != String(EXAMPLE))
        _assert_invalid(text, keys[i], "is missing")
    var froms: List[String] = [
        "hosted_runner = true",
        'refs         = ["refs/tags/*"]',
        'refs         = ["refs/tags/*"]',
        "max_entries            = 20000",
        "max_entries            = 20000",
    ]
    var tos: List[String] = [
        'hosted_runner = "yes"',
        'refs = "refs/tags/*"',
        "refs = [1]",
        'max_entries = "20000"',
        "max_entries = -1",
    ]
    var wrong_keys: List[String] = [
        "trusted_signers.hosted_runner",
        "trusted_signers.refs",
        "trusted_signers.refs",
        "bounds.max_entries",
        "bounds.max_entries",
    ]
    var whys: List[String] = [
        "is a string, not a boolean",
        "is a string, not a list of strings",
        "is an integer, not a list of strings",
        "is a string, not a whole number from 0 up",
        "is an integer, not a whole number from 0 up",
    ]
    for i in range(len(froms)):
        _assert_invalid(_with(froms[i], tos[i]), wrong_keys[i], whys[i])
    var example = String(EXAMPLE)
    var bounds_at = example.find("[bounds]").or_else(-1)
    var bounds = String("bounds = 5\n") + _slice(example, 0, bounds_at)
    _assert_invalid(bounds, "bounds", "is an integer, not a table")


# The other side of the boundary: one byte more, or one second less, is a
# fetch bound too small with both numbers. Catches an off-by-one in the rate
# check, or a message without the two numbers.
def test_one_byte_over_is_refused_with_fetch_bound_too_small() raises:
    var bytes: List[UInt64] = [262145, 2100 * 262144 + 1]
    var secs: List[UInt64] = [1, 2100]
    for i in range(len(bytes)):
        var e = _bounds_refusal(_fetch(bytes[i], secs[i]))
        assert_equal(e.kind, ConfigError.FETCH_BOUND_TOO_SMALL)
        assert_equal(e.max_package_bytes, bytes[i])
        assert_equal(e.fetch_timeout_secs, secs[i])
        assert_equal(
            String(e),
            String("bounds.max_package_bytes ")
            + String(bytes[i])
            + " cannot be fetched in bounds.fetch_timeout_secs "
            + String(secs[i])
            + " at 256 KiB/s",
        )
    var text = _with("fetch_timeout_secs     = 2100", "fetch_timeout_secs = 2047")
    var e = _refusal(text)
    assert_equal(e.kind, ConfigError.FETCH_BOUND_TOO_SMALL)
    assert_equal(e.max_package_bytes, UInt64(536870912))
    assert_equal(e.fetch_timeout_secs, UInt64(2047))
    assert_equal(
        String(e),
        "bounds.max_package_bytes 536870912 cannot be fetched in bounds.fetch_timeout_secs 2047 at 256 KiB/s",
    )


# Catches a bound check that overflows: the largest number everywhere is
# refused, not a crash; so is a timeout whose product with the rate does not
# fit, from a text; and a number TOML cannot hold is a syntax error.
def test_huge_values_do_not_overflow_the_bound_check() raises:
    var huge = Bounds(
        max_package_bytes=UInt64.max,
        max_unpacked_bytes=UInt64.max,
        max_entries=UInt64.max,
        fetch_timeout_secs=UInt64.max,
        attestation_timeout_secs=UInt64.max,
        force_start_secs=UInt64.max,
        force_settle_secs=UInt64.max,
    )
    var overflow = "is too large: the bytes it allows at 256 KiB/s do not fit in 64 bits"
    var e = _bounds_refusal(huge)
    assert_equal(e.kind, ConfigError.INVALID)
    assert_equal(e.key, "bounds.fetch_timeout_secs")
    assert_equal(String(e), String("the daemon config's bounds.fetch_timeout_secs ") + overflow)
    var text = _with("fetch_timeout_secs     = 2100", "fetch_timeout_secs = 9223372036854775807")
    _assert_invalid(text, "bounds.fetch_timeout_secs", overflow)
    var syntax = _with("max_entries            = 20000", "max_entries = 18446744073709551615")
    _assert_syntax(syntax, _line_number_of("max_entries"))
    _bounds_accepted(_fetch(UInt64.max // 2, UInt64.max // MIN_FETCH_BYTES_PER_SEC))


# Catches a bound of 0: each of the six is refused, naming it.
def test_zero_bounds_are_refused() raises:
    var keys: List[String] = [
        "max_package_bytes",
        "max_unpacked_bytes",
        "max_entries",
        "fetch_timeout_secs",
        "attestation_timeout_secs",
        "force_start_secs",
    ]
    for i in range(len(keys)):
        var line = _line_starting(keys[i])
        var text = _with(line, keys[i] + " = 0")
        _assert_invalid(text, "bounds." + keys[i], "is 0; every bound is from 1 up")


# Catches an unpacked bound below the package bound; equal is accepted.
def test_unpacked_smaller_than_package_is_refused() raises:
    var text = _with("max_unpacked_bytes     = 2147483648", "max_unpacked_bytes = 536870911")
    _assert_invalid(text, "bounds.max_unpacked_bytes", "is less than max_package_bytes")
    var equal = _with("max_unpacked_bytes     = 2147483648", "max_unpacked_bytes = 536870912")
    _ = _load(equal)


# Catches a CA digest that is not one, a URL that is not `https://`, a URL with
# a host, port or path outside the grammar, and a signer value that is empty or
# holds white space; each refusal names its key and says its reason.
def test_bad_ca_digest_and_non_https_urls_are_refused() raises:
    var digests: List[String] = [
        "",
        _slice(CA, 0, 63),
        String(CA) + "0",
        "g" + _from(CA, 1),
        " " + _from(CA, 1),
    ]
    for i in range(len(digests)):
        _assert_invalid(_with(CA, digests[i]), "ca_sha256", SHA_WHY)
    var upper = _with(CA, String(CA).upper())
    assert_equal(_load(upper).ca_sha256.as_str(), CA)

    var urls = List[String]()
    var whys = List[String]()
    _add(urls, whys, "http://coordinator.example:8443", NOT_HTTPS)
    _add(urls, whys, "coordinator.example", NO_SCHEME)
    _add(urls, whys, "https://", HOST_WHY)
    _add(urls, whys, "https://user@coordinator.example", HOST_WHY)
    _add(urls, whys, "https://coordinator.example:0", PORT_WHY)
    _add(urls, whys, "https://coordinator.example:65536", PORT_WHY)
    _add(urls, whys, "https://coordinator.example:", PORT_WHY)
    _add(urls, whys, "https://coordinator.example:{port}", PORT_WHY)
    _add(urls, whys, "https://coordinator.example/a b", PATH_WHY)
    _add(urls, whys, "https://coordinator.example/?x=1", PATH_WHY)
    _add(urls, whys, "https://coordinator.example#top", HOST_WHY)
    _add(urls, whys, "https://[]", HOST_WHY)
    _add(urls, whys, "ftp://coordinator.example", NOT_HTTPS)
    _assert_url_refusals("https://coordinator.example:8443", "coordinator", urls, whys)
    _assert_url_refusals("https://releases.example", "release_channel", urls, whys)

    var accepted: List[String] = [
        "https://releases.example/channel/stable",
        "https://192.0.2.1:443",
        "https://[2001:db8::1]:8443/x",
        "https://[2001:db8::1]",
    ]
    for i in range(len(accepted)):
        var config = _load(_with("https://releases.example", accepted[i]))
        assert_equal(config.release_channel.value().as_str(), accepted[i])

    var froms: List[String] = [
        '"komira-ai"',
        '"komira-ai"',
        '".github/workflows/release.yml"',
        '["refs/tags/*"]',
        '["refs/tags/*"]',
        '["refs/tags/*"]',
    ]
    var tos: List[String] = [
        '""',
        '"komira ai"',
        '"a\\tb"',
        "[]",
        '["refs/tags/*", ""]',
        '["refs/heads/a b"]',
    ]
    var keys: List[String] = [
        "trusted_signers.organisation",
        "trusted_signers.organisation",
        "trusted_signers.workflow",
        "trusted_signers.refs",
        "trusted_signers.refs",
        "trusted_signers.refs",
    ]
    var signer_whys: List[String] = [
        WHITE_SPACE,
        WHITE_SPACE,
        WHITE_SPACE,
        "is empty; at least one ref glob is needed",
        String('holds "", which ') + WHITE_SPACE,
        String('holds "refs/heads/a b", which ') + WHITE_SPACE,
    ]
    for i in range(len(froms)):
        _assert_invalid(_with(froms[i], tos[i]), keys[i], signer_whys[i])


# Catches an IPv6 literal judged by its characters only, and a path grammar
# narrower or wider than a URL path: a bracketed host must parse as an IPv6
# address; a path may hold escapes, sub-delimiters, `:` and `@`, and a `%` must
# start two hex digits.
def test_bracketed_hosts_and_url_paths_are_checked_as_url_parts() raises:
    var urls = List[String]()
    var whys = List[String]()
    _add(urls, whys, "https://[1]", HOST_WHY)
    _add(urls, whys, "https://[::1::]", HOST_WHY)
    _add(urls, whys, "https://[g::1]", HOST_WHY)
    _add(urls, whys, "https://[1:2:3:4:5:6:7:8:9]", HOST_WHY)
    _add(urls, whys, "https://[:::]", HOST_WHY)
    _add(urls, whys, "https://[192.0.2.1]", HOST_WHY)
    _add(urls, whys, "https://releases.example/a%2", PATH_WHY)
    _add(urls, whys, "https://releases.example/a%zz", PATH_WHY)
    _add(urls, whys, "https://releases.example/a%", PATH_WHY)
    _add(urls, whys, "https://releases.example/{x}", PATH_WHY)
    _add(urls, whys, "https://releases.example/a\\b", PATH_WHY)
    _assert_url_refusals("https://releases.example", "release_channel", urls, whys)

    var accepted: List[String] = [
        "https://[0:0:0:0:0:0:0:1]:8443",
        "https://[2001:db8:0:0:0:0:0:1]",
        "https://[::ffff:192.0.2.1]",
        "https://releases.example/a%20b/c+d",
        "https://releases.example/x;v=1,2",
        "https://releases.example/~u/@x/a:b/!$&'()*=",
        "https://releases.example/%7E",
    ]
    for i in range(len(accepted)):
        var config = _load(_with("https://releases.example", accepted[i]))
        assert_equal(config.release_channel.value().as_str(), accepted[i])


# The boundaries of the signer strings: 256 printable ASCII bytes are accepted
# for the organisation, the workflow and each ref glob, 257 are refused, and so
# are a non-ASCII and a control character, each naming its key and quoting the
# ref it holds. Catches a bound moved by one, or a non-ASCII byte taken.
def test_signer_strings_are_1_to_256_printable_ascii_bytes() raises:
    var keys: List[String] = ["organisation", "workflow", "refs"]
    var bad_values: List[String] = [_repeat("a", 257), "é", "a\\u0007b"]
    var bad_quoted: List[String] = [
        String('"') + _repeat("a", 257) + '"',
        String('"é"'),
        String('"a\\u{7}b"'),
    ]
    var longest = _repeat("a", 256)
    for k in range(len(keys)):
        var key = keys[k]
        var good = _load(_signer_text(key, longest))
        var found = String()
        if key == "organisation":
            found = good.trusted_signers.organisation.copy()
        elif key == "workflow":
            found = good.trusted_signers.workflow.copy()
        else:
            found = good.trusted_signers.refs[1].copy()
        assert_equal(found, longest, key)
        for b in range(len(bad_values)):
            var why = String(WHITE_SPACE)
            if key == "refs":
                why = String("holds ") + bad_quoted[b] + ", which " + WHITE_SPACE
            _assert_invalid(_signer_text(key, bad_values[b]), "trusted_signers." + key, why)


def _signer_text(key: String, value: String) raises -> String:
    """EXAMPLE with `value` as the organisation, the workflow, or a second ref glob (written as TOML text)."""
    if key == "organisation":
        return _with('"komira-ai"', String('"') + value + '"')
    if key == "workflow":
        return _with('".github/workflows/release.yml"', String('"') + value + '"')
    return _with('["refs/tags/*"]', String('["refs/tags/*", "') + value + '"]')


# Catches an unknown key reported after a value is judged: an unknown key and
# an invalid value together are the unknown key.
def test_an_unknown_key_is_reported_before_an_invalid_value() raises:
    var text = String("extra = 1\n") + _with("https://releases.example", "http://releases.example")
    _assert_unknown(text, "", "extra")
    var second = _with("max_entries            = 20000", "max_entries = 0\nmax_files = 1")
    _assert_unknown(second, "bounds", "max_files")


# Catches a parse error that does not say where: the line of the error is
# given, as the kind, the line and the start of the text.
def test_a_syntax_error_names_its_line() raises:
    var text = _with("max_entries            = 20000", "max_entries = = 1")
    _assert_syntax(text, _line_number_of("max_entries"))
    _assert_syntax("x = ", 1)


# B8: the format grows only through an explicit step. Today an unknown key is
# refused in every table, so a later release that adds a key must also add a
# schema value (`schema = 2`) that an older daemon refuses by name, never a key
# an older daemon would silently ignore. The daemon config has no `schema` key
# yet, so `schema` itself is an unknown key.
def test_config_files_accept_a_future_additive_key_only_through_a_new_schema_value() raises:
    _assert_unknown(String("min_free_bytes = 1\n") + EXAMPLE, "", "min_free_bytes")
    var future = _with("force_start_secs       = 60", "force_start_secs = 60\nmin_free_bytes = 1")
    _assert_unknown(future, "bounds", "min_free_bytes")
    _assert_unknown(String("schema = 2\n") + EXAMPLE, "", "schema")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
