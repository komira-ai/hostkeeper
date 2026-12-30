# =============================================================================
# test_hook_flags.mojo -- the flags the hook reads from the settings file: the `[prepare]` table, the `[serve]` table as the
# flags of `pxe serve` (read by `serve_flags`, the one parser of them), the release URL, and the one-line form of the parser's
# refusals.
# =============================================================================
#
# New in the Mojo port: the Rust tests of these parts are those of `cli` (crates/hostkeeper-pxe/src/cli_tests.rs), which are
# ported in test_cli*.mojo. These tests hold what the hook takes from them: the defaults, every value check of the `serve`
# flags in the words of clap, and `one_line`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.hook_flags import (
    CA_BUNDLE,
    DOWNLOAD_TIMEOUT_SECS,
    FlagsRefused,
    GH,
    PrepareFlags,
    TRUSTED_ROOT,
    one_line,
    release_url,
)
from hostkeeper_pxe.hook_kit import strings
from hostkeeper_pxe.serve_flags import serve_flags


def _serve(*extra: String) -> List[String]:
    """The arguments of a router-mode `[serve]` table, then `extra`."""
    var args = strings(
        "--mode", "router", "--address", "192.0.2.10", "--coordinator", "https://192.0.2.1:8444", "--ca-file", "/c",
        "--token-file", "/t", "--daemon-config", "/etc/hostkeeper.toml", "--ssh-authorized-keys", "/k", "--user-id",
        "65534", "--group-id", "65534",
    )
    for one in extra:
        args.append(one.copy())
    return args^


def _refusal(args: List[String]) raises -> String:
    try:
        _ = serve_flags("/s.toml", args, "/boot/1.2.3")
    except e:
        return String(e)
    raise Error("the flags were taken: " + String(" ").join(args))


def test_the_serve_table_names_the_daemon_config() raises:
    """Proves a complete `[serve]` table is taken and gives the daemon config's path, whatever optional flags it holds
    (the disk, the console, partitions, kernel parameters, a reinstall id, the timeout). Catches a prepare that checks a table
    the serve would take and then fails on."""
    assert_equal(serve_flags("/s.toml", _serve(), "/boot/1.2.3").daemon_config, "/etc/hostkeeper.toml")
    var more = _serve(
        "--install-disk", "path=/dev/nvme0n1", "--serial-console", "ttyS0", "--kernel-parameter", "quiet",
        "--tftp-timeout-ms", "250", "--dhcp-listen", "127.0.0.1:6767",
    )
    assert_equal(serve_flags("/s.toml", more, "/boot/1.2.3").daemon_config, "/etc/hostkeeper.toml")


def test_each_serve_value_is_checked_as_the_flag_reads_it() raises:
    """Proves a missing flag, an unknown one, a flag the settings may not set, a mode that is neither, an address that is not
    IPv4, a socket address that is not one, an id above 32 bits, a timeout of 0, and a disk, console, partition, kernel
    parameter or host id its reader refuses, are each refused in one line. Catches a value taken here that `serve` refuses
    later, after gigabytes were fetched."""
    var missing = List[String]()
    assert_true(_refusal(missing).startswith("the following required arguments were not provided: "))
    assert_equal(_refusal(_serve("--bogus", "1")), "unexpected argument '--bogus' found")
    assert_equal(
        _refusal(_serve("--dir", "/x")), "the argument '--dir <DIR>' cannot be used multiple times"
    )
    var bad_mode = _serve()
    bad_mode[1] = "both"
    assert_equal(
        _refusal(bad_mode), "invalid value 'both' for '--mode <MODE>' [possible values: proxy, router]"
    )
    var bad_address = _serve()
    bad_address[3] = "192.0.2"
    assert_true(_refusal(bad_address).startswith("invalid value '192.0.2' for '--address <ADDRESS>'"))
    assert_true(_refusal(_serve("--dhcp-listen", "192.0.2.4")).startswith("invalid value '192.0.2.4' for '--dhcp-listen"))
    assert_true(_refusal(_serve("--http-listen", "192.0.2.4:99999")).startswith("invalid value"))
    assert_true(_refusal(_serve("--proxy-listen", ":4011")).startswith("invalid value"))
    assert_true(_refusal(_serve("--tftp-listen", "192.0.2.4:x")).startswith("invalid value"))
    var big = _serve()
    big[len(big) - 3] = "4294967296"
    assert_true(_refusal(big).startswith("invalid value '4294967296' for '--user-id <USER_ID>'"))
    var big_group = _serve()
    big_group[len(big_group) - 1] = "4294967296"
    assert_true(_refusal(big_group).startswith("invalid value '4294967296' for '--group-id <GROUP_ID>'"))
    assert_true(_refusal(_serve("--tftp-timeout-ms", "0")).startswith("invalid value '0' for '--tftp-timeout-ms"))
    assert_true(_refusal(_serve("--install-disk", "sda")).startswith("invalid value 'sda' for '--install-disk"))
    assert_true(_refusal(_serve("--serial-console", "nope")).startswith("invalid value 'nope' for '--serial-console"))
    assert_true(_refusal(_serve("--extra-partition", "x")).startswith("invalid value 'x' for '--extra-partition"))
    assert_true(_refusal(_serve("--kernel-parameter", "a b")).startswith("invalid value 'a b' for '--kernel-parameter"))
    assert_true(_refusal(_serve("--reinstall", "x y")).startswith("invalid value 'x y' for '--reinstall"))


def test_the_prepare_table_is_read_with_its_defaults() raises:
    """Proves an empty `[prepare]` table gives the bundle, `gh` and trusted root the hostkeeper deb installs, the four-hour
    bound and both platforms (none named); a table with keys gives them. Catches a default that is not the deb's path."""
    var none = PrepareFlags.parse(List[String]())
    assert_equal(none.ca_bundle, String(CA_BUNDLE))
    assert_equal(none.gh, String(GH))
    assert_equal(none.trusted_root, String(TRUSTED_ROOT))
    assert_equal(none.download_timeout_secs, DOWNLOAD_TIMEOUT_SECS)
    assert_equal(len(none.platforms), 0)
    var given = PrepareFlags.parse(
        strings(
            "--platform", "linux-arm64", "--platform", "linux-x86_64", "--ca-bundle", "/b", "--gh", "/g",
            "--trusted-root", "/r", "--download-timeout-secs", "9",
        )
    )
    assert_equal(len(given.platforms), 2)
    assert_true(given.platforms[0] == BootPlatform.LINUX_ARM64)
    assert_equal(given.ca_bundle, "/b")
    assert_equal(given.gh, "/g")
    assert_equal(given.trusted_root, "/r")
    assert_equal(given.download_timeout_secs, 9)
    var refused = String()
    try:
        _ = PrepareFlags.parse(strings("--platform", "macos-arm64"))
    except e:
        refused = String(e)
    assert_true(refused.startswith("invalid value 'macos-arm64' for '--platform <PLATFORMS>': "), refused)
    try:
        _ = PrepareFlags.parse(strings("--bogus"))
    except e:
        refused = String(e)
    assert_equal(refused, "unexpected argument '--bogus' found")


def test_a_release_url_is_https_with_no_query_or_fragment() raises:
    """Proves `https://` followed by printable characters is taken, and anything else (http, empty host, a query, a fragment,
    a space) is refused with the Rust's words. Catches a release fetched over plain http."""
    assert_equal(release_url("https://releases.example/v1"), "https://releases.example/v1")
    for bad in strings("http://x.example", "https://", "https://x.example?y", "https://x.example#y", "https://x.example y", "ftp://x.example", ""):
        var refused = String()
        try:
            _ = release_url(bad)
        except e:
            refused = String(e)
        assert_equal(refused, "not an https:// URL without a query or fragment", bad)
    assert_true(FlagsRefused("a") == FlagsRefused("a"))
    assert_true(FlagsRefused("a") != FlagsRefused("b"))


def test_one_line_cuts_the_usage_and_the_empty_lines() raises:
    """Proves the parser's refusal is cut at its usage text, loses its `error: ` prefixes, empty lines and the pointer to
    `--help`, and is joined on one line. Catches a multi-line refusal in the report's detail."""
    var text = "error: the first\n\nerror: the second\n  indented\n\nUsage: pxe serve [OPTIONS]\n\nFor more information, try '--help'.\n"
    assert_equal(one_line(text), "the first the second indented")
    assert_equal(one_line(""), "")
    assert_equal(one_line("For more information, try '--help'.\nbody"), "body")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
