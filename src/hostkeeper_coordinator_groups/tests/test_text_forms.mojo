# =============================================================================
# test_text_forms.mojo -- the odd forms of what the outbound reads parse: UTF-8, numbers of the metrics, and addresses.
# =============================================================================
#
# The Rust crate leans on `std::str::from_utf8`, `f64::from_str` and the `http` crate's URI parser for these, and tests none of
# them itself. The parsers here are written by hand, so each form they accept or refuse has a test: the table of
# `is_utf8`, the numbers `parse` reads of a sample's value (as `f64::from_str` reads them), the addresses of the job server's
# metrics and of an origin that are refused for their port, their host or their shape.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_decide.ordered import pair_key

from hostkeeper_coordinator_groups.metrics_text import parse
from hostkeeper_coordinator_groups.metrics_url import MetricsUrl, UrlError
from hostkeeper_coordinator_groups.origin_url import OriginUrl, OriginUrlError
from hostkeeper_coordinator_groups.text_bytes import is_utf8, text_of


def _of(*values: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for v in values:
        out.append(UInt8(v))
    return out^


# Proves: text is UTF-8 when each character is the shortest form of a scalar value: ASCII, two, three and four byte characters
# are; a lone continuation byte, an overlong form (`C0 80`, `E0 80 80`, `F0 80 80 80`), a surrogate (`ED A0 80`), a scalar past
# U+10FFFF (`F4 90 80 80`, `F5`), a character cut short at the end and a continuation byte that is none are not.
# Catches: a metrics text taken whole that is not text, which would be read as the refusals of hosts that do not exist.
def test_utf8_is_the_shortest_form_of_each_scalar() raises:
    assert_true(is_utf8(_of()))
    assert_true(is_utf8(_of(0x61, 0x7F)))
    assert_true(is_utf8(_of(0xC3, 0xA9)))
    assert_true(is_utf8(_of(0xE2, 0x82, 0xAC)))
    assert_true(is_utf8(_of(0xED, 0x9F, 0xBF)))
    assert_true(is_utf8(_of(0xF0, 0x9F, 0x98, 0x80)))
    assert_true(is_utf8(_of(0xF4, 0x8F, 0xBF, 0xBF)))
    assert_false(is_utf8(_of(0x80)))
    assert_false(is_utf8(_of(0xC0, 0x80)))
    assert_false(is_utf8(_of(0xC1, 0xBF)))
    assert_false(is_utf8(_of(0xE0, 0x80, 0x80)))
    assert_false(is_utf8(_of(0xED, 0xA0, 0x80)))
    assert_false(is_utf8(_of(0xF0, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(_of(0xF4, 0x90, 0x80, 0x80)))
    assert_false(is_utf8(_of(0xF5, 0x80, 0x80, 0x80)))
    assert_false(is_utf8(_of(0xFF)))
    assert_false(is_utf8(_of(0xC3)))
    assert_false(is_utf8(_of(0xE2, 0x82)))
    assert_false(is_utf8(_of(0xF0, 0x9F, 0x98)))
    assert_false(is_utf8(_of(0xC3, 0x28)))
    assert_false(is_utf8(_of(0xE2, 0x82, 0x28)))
    assert_false(is_utf8(_of(0xF0, 0x9F, 0x28, 0x80)))
    assert_false(is_utf8(_of(0xF0, 0x9F, 0x98, 0x28)))
    assert_equal(text_of(_of(0x61, 0xC3, 0xA9)), "a\u00e9")


def _count(value: String) -> Optional[UInt64]:
    """The count `parse` reads of a refusal sample whose value is `value`; none when the sample is passed over."""
    var reading = parse('js_placement_refusals_total{host="h",reason="cpu"} ' + value + "\n")
    return reading.refusals.get(pair_key("h", "cpu"))


def _booked(value: String) -> Bool:
    return parse('js_host_cpu_booked_millicores{host="h"} ' + value + "\n").booked.contains("h")


# Proves: the value of a sample is read as Rust's `f64::from_str` reads it, as a count: an integer, a fraction, an exponent of
# either sign, a leading `+`, and `inf` or `nan` in any case are numbers; a count past 64 bits is the most there is, a negative
# one, a NaN and an infinity are 0, and a text that is no float (`1e`, `.`, `e5`, `12abc`) passes the sample over. A host is
# booked when its value is above zero, whatever its form.
# Catches: a counter of `1e3` read as no refusal, a count that wraps past 64 bits, and `nan` read as booked.
def test_the_value_of_a_sample_is_read_as_a_float() raises:
    assert_equal(_count("1e3").value(), 1000)
    assert_equal(_count("1E2").value(), 100)
    assert_equal(_count("1e+2").value(), 100)
    assert_equal(_count("5e-1").value(), 0)
    assert_equal(_count(".5").value(), 0)
    assert_equal(_count("5.").value(), 5)
    assert_equal(_count("+7").value(), 7)
    assert_equal(_count("-0").value(), 0)
    assert_equal(_count("inf").value(), 0)
    assert_equal(_count("Infinity").value(), 0)
    assert_equal(_count("-Infinity").value(), 0)
    assert_equal(_count("nan").value(), 0)
    assert_equal(_count("18446744073709551616").value(), 0xFFFF_FFFF_FFFF_FFFF)
    assert_equal(_count("1e30").value(), 0xFFFF_FFFF_FFFF_FFFF)
    assert_false(Bool(_count("1e")))
    assert_false(Bool(_count("1e+")))
    assert_false(Bool(_count("e5")))
    assert_false(Bool(_count(".")))
    assert_false(Bool(_count("12abc")))
    assert_true(_booked("0.5"))
    assert_true(_booked("+Inf"))
    assert_true(_booked("1e3"))
    assert_false(_booked("0"))
    assert_false(_booked("-1"))
    assert_false(_booked("NaN"))
    assert_false(_booked("1e"))


# Proves: a text whose last line has no newline is read to its end.
# Catches: a metrics text cut at its last sample.
def test_the_last_line_needs_no_newline() raises:
    var reading = parse('js_placement_refusals_total{host="h",reason="cpu"} 3')
    assert_equal(reading.refusals.get(pair_key("h", "cpu")).value(), 3)


def _metrics_error(text: String) raises -> UInt8:
    try:
        _ = MetricsUrl.parse(text)
    except e:
        return e.kind
    raise Error("the address was not refused: " + text)


# Proves: a metrics address is refused as not `http://` for an empty authority, a port that is empty, 0, past 65535, too long or
# not digits, an IPv6 host with no closing bracket, text after the bracket, or no host; and an address with a scheme in capitals,
# an IPv6 host with no port and the highest port are taken.
# Catches: an address read to another host or port than it names.
def test_a_metrics_address_with_a_bad_port_or_host_is_refused() raises:
    var bad = List[String]()
    bad.append("http://")
    bad.append(String("http://") + "ho st/metrics")
    bad.append("http:///metrics")
    bad.append(String("http://") + "host:")
    bad.append(String("http://") + "host:0/metrics")
    bad.append(String("http://") + "host:65536/metrics")
    bad.append(String("http://") + "host:123456/metrics")
    bad.append(String("http://") + "host:80x/metrics")
    bad.append("http://[::1/metrics")
    bad.append("http://[::1]x/metrics")
    bad.append("http://[::1]:0/metrics")
    bad.append("http://:80/metrics")
    bad.append("http://[]:80/metrics")
    for i in range(len(bad)):
        assert_equal(_metrics_error(bad[i]), UrlError.NOT_HTTP)
    assert_equal(MetricsUrl.parse(String("HTTP://") + "Host/m").host, "Host")
    assert_equal(MetricsUrl.parse("http://[::1]/m").port, 80)
    assert_equal(MetricsUrl.parse(String("http://") + "h:65535").port, 65535)
    assert_equal(MetricsUrl.parse(String("http://") + "h:1/x").path, "/x")
    assert_true(MetricsUrl.parse(String("http://") + "h/a") == MetricsUrl.parse(String("http://") + "h/a"))
    assert_true(MetricsUrl.parse(String("http://") + "h/a") != MetricsUrl.parse(String("http://") + "h/b"))


def _origin_error(text: String) raises -> UInt8:
    try:
        _ = OriginUrl.parse(text)
    except e:
        return e.kind
    raise Error("the URL was not refused: " + text)


# Proves: an origin is refused as no URL for an empty authority or a port that is empty, 0, past 65535, too long or not digits;
# and for a host with an empty label, a label that starts or ends with `-`, a label past 63 bytes, a name past 253 bytes, a
# character a name does not have, or no name, as a host a certificate cannot be checked for; a name with `_` and digits is one.
# Catches: an origin whose host the certificate check would take for another.
def test_an_origin_with_a_bad_port_or_host_is_refused() raises:
    var not_url = List[String]()
    not_url.append("https:///x")
    not_url.append("https://origin.example:")
    not_url.append("https://origin.example:0")
    not_url.append("https://origin.example:65536")
    not_url.append("https://origin.example:123456")
    not_url.append("https://origin.example:44x")
    for i in range(len(not_url)):
        assert_equal(_origin_error(not_url[i]), OriginUrlError.NOT_URL)
    var long_label = String("a") * 64
    var long_name = String("a.") * 127
    var hosts = List[String]()
    hosts.append("https://:443")
    hosts.append(String("https://") + "a..b")
    hosts.append(String("https://") + ".a")
    hosts.append("https://a-.example")
    hosts.append("https://-a.example")
    hosts.append(String("https://") + "a-")
    hosts.append(String("https://") + "a.")
    hosts.append("https://exa!mple")
    hosts.append("https://" + long_label + ".example")
    hosts.append("https://" + long_name)
    for i in range(len(hosts)):
        assert_equal(_origin_error(hosts[i]), OriginUrlError.HOST)
    assert_equal(OriginUrl.parse("https://a_b-1.example:65535").port(), 65535)
    assert_true(OriginUrl.parse("https://" + String("a") * 63).host().byte_length() == 63)
    assert_true(OriginUrl.parse("https://o.example/a") == OriginUrl.parse("https://o.example/a"))
    assert_true(OriginUrl.parse("https://o.example/a") != OriginUrl.parse("https://o.example/b"))
    assert_equal(String(OriginUrl.parse("https://o.example:8443/a/")), "https://o.example:8443/a")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
