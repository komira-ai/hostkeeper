# =============================================================================
# test_listen_check.mojo -- the start's checks of the listen addresses, and the names and addresses the server certificate takes from them.
# =============================================================================
#
# The port of the listen tests of crates/hostkeeper-coordinator/tests/: lan_listen.rs (`lan_listen_needs_enrollment_and_the_address_of_one_interface`,
# `a_wildcard_lan_listener_needs_the_address_the_certificate_and_daemons_use`, `a_lan_name_that_is_no_dns_name_stops_the_start`),
# private_listen_wildcard.rs and health_listen.rs (`a_wildcard_health_address_needs_its_opt_in_and_one_interface_does_not`), and of the names and
# addresses of `LanFlags::named` and `LanFlags::dns_names`.
#
#   lan_listen_needs_enrollment_and_the_address_of_one_interface (the address half)     -> test_a_wildcard_lan_listen_is_refused_without_its_opt_in
#   a_wildcard_lan_listener_needs_the_address_the_certificate_and_daemons_use           -> test_a_wildcard_lan_listen_with_its_opt_in_is_taken_and_a_wildcard_lan_address_never_is
#   a_lan_name_that_is_no_dns_name_stops_the_start                                      -> test_a_lan_name_that_is_no_dns_name_is_refused_with_its_reason
#   private_listen_wildcard.rs                                                          -> test_a_wildcard_private_listen_needs_its_opt_in_...
#   a_wildcard_health_address_needs_its_opt_in_and_one_interface_does_not               -> test_a_wildcard_health_listen_needs_its_opt_in_...
#
# Differences from the Rust, stated:
#
# - Nothing here starts a coordinator: the Rust tests drive `start` and read the refusal from it, these call the check (over plain values, and once
#   over the flags of `serve`) and read the refusal's text; the text of each refusal is the Rust Display, asserted in full.
# - The flags' own relations (`--lan-listen` needs enrollment, `--lan-listen-wildcard` needs `--lan-address`) are the parser's and are tested with it
#   (test_flags_serve); the refusal of a certificate file not written before the check is `build`'s order, tested with it (test_start).
# =============================================================================

from hostkeeper_config import IpAddr
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator.flags import ServeFlags, serve_flags
from hostkeeper_coordinator.listen_check import (
    check_listen,
    check_listen_values,
    lan_name_refusal,
    server_dns_names,
    server_ips,
)
from hostkeeper_coordinator.start_error import StartError


struct _Listen(Copyable, Movable):
    """The listen flags of a start, each at its default (off); a test sets the ones it is about."""

    var private_listen: String
    var private_wildcard: Bool
    var lan_listen: Optional[String]
    var lan_wildcard: Bool
    var lan_address: Optional[String]
    var lan_names: List[String]
    var health_listen: Optional[String]
    var health_wildcard: Bool

    def __init__(out self):
        self.private_listen = String("192.0.2.1:2")
        self.private_wildcard = False
        self.lan_listen = Optional[String]()
        self.lan_wildcard = False
        self.lan_address = Optional[String]()
        self.lan_names = List[String]()
        self.health_listen = Optional[String]()
        self.health_wildcard = False

    def check(self) raises StartError:
        check_listen_values(
            self.private_listen,
            self.private_wildcard,
            self.lan_listen,
            self.lan_wildcard,
            self.lan_address,
            self.lan_names,
            self.health_listen,
            self.health_wildcard,
        )

    def refusal(self) raises -> String:
        """The text of the refusal of these flags; an error when they are taken."""
        try:
            self.check()
        except e:
            return e.text.copy()
        raise Error("taken: private=" + self.private_listen)


def _private_text(addr: String) -> String:
    return (
        "--private-listen: "
        + addr
        + " is a wildcard address; the private listener takes CI's calls and the operator's, so name the address of one interface, or give"
        + " --private-listen-wildcard in a network namespace whose interfaces are loopback and one private network"
    )


def _lan_text(addr: String) -> String:
    return (
        "--lan-listen: "
        + addr
        + " is a wildcard address; the LAN listener's address is named in the server certificate, so name the address of one interface, or give"
        + " --lan-listen-wildcard and --lan-address where the port is published on the host"
    )


def _lan_address_text(ip: String) -> String:
    return (
        "--lan-address: "
        + ip
        + " is a wildcard address; it is the address daemons dial and the server certificate names, so name the address of one interface of the LAN"
    )


def _health_text(addr: String) -> String:
    return (
        "--health-listen: "
        + addr
        + " is a wildcard address; the health listener answers with no token and no TLS, so name a loopback address or the address of one interface, or"
        + " give --health-listen-wildcard in a network namespace whose interfaces are loopback and one private network"
    )


comptime _CHARACTER = "has a character other than a-z, 0-9, '-' and '.'"


def _name_text(name: String, reason: String) -> String:
    return "--lan-name \"" + name + "\": " + reason


def _text_of(ips: List[IpAddr]) -> String:
    """The addresses written one after the other, `,` between them."""
    var out = String()
    for i in range(len(ips)):
        if i > 0:
            out += ","
        out += String(ips[i])
    return out^


def _joined(names: List[String]) -> String:
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


# Catches: a private listener that takes a wildcard nobody opted into, one spelling of a wildcard that slips through, or a refusal that names the
# address as it was spelled, not as `SocketAddr` writes it.
def test_a_wildcard_private_listen_needs_its_opt_in_and_each_spelling_is_refused_by_name() raises:
    """Proves: each spelling of a wildcard `--private-listen` (IPv4, IPv6, the IPv4 one written as IPv6, an IPv6 zero written long) is refused with the
    exact text, naming the address as Rust writes it; the same address with `--private-listen-wildcard` is taken."""
    var spellings = List[String]()
    var written = List[String]()
    spellings.append("0.0.0.0:2")
    written.append("0.0.0.0:2")
    spellings.append("[::]:2")
    written.append("[::]:2")
    spellings.append("[::ffff:0.0.0.0]:2")
    written.append("[::ffff:0.0.0.0]:2")
    spellings.append("[0:0:0:0:0:0:0:0]:2")
    written.append("[::]:2")
    for i in range(len(spellings)):
        var listen = _Listen()
        listen.private_listen = spellings[i]
        assert_equal(listen.refusal(), _private_text(written[i]), spellings[i])
        listen.private_wildcard = True
        listen.check()


# Catches: an opt-in that rewrites or refuses an address that was already taken, or a check that takes a loopback or interface address for a wildcard.
def test_a_private_listen_of_one_interface_is_taken_with_or_without_the_opt_in() raises:
    """Proves: loopback, an address of one interface and an IPv4 address written as IPv6 are taken as the private listener with and without the opt-in."""
    var taken = List[String]()
    taken.append("127.0.0.1:2")
    taken.append("192.0.2.1:2")
    taken.append("[::1]:2")
    taken.append("[2001:db8::1]:2")
    taken.append("[::ffff:192.0.2.1]:2")
    for i in range(len(taken)):
        var listen = _Listen()
        listen.private_listen = taken[i]
        listen.check()
        listen.private_wildcard = True
        listen.check()


# Catches: an opt-in that also opens the LAN listener, whose address the server certificate names, or the health listener, which answers with no token
# and no TLS.
def test_the_private_opt_in_leaves_the_other_listeners_checked_as_before() raises:
    """Proves: with `--private-listen-wildcard` and a wildcard private listener, a wildcard `--lan-listen` is refused as `--lan-listen` and a wildcard
    `--health-listen` as `--health-listen`, each with its own text."""
    var listen = _Listen()
    listen.private_listen = String("0.0.0.0:2")
    listen.private_wildcard = True
    listen.lan_listen = Optional[String]("0.0.0.0:3")
    assert_equal(listen.refusal(), _lan_text("0.0.0.0:3"))
    listen.lan_listen = Optional[String]()
    listen.health_listen = Optional[String]("[::]:9")
    assert_equal(listen.refusal(), _health_text("[::]:9"))


# Catches: a LAN listener bound to every interface whose certificate would name an address no daemon dials, and a refusal that names the wrong address.
def test_a_wildcard_lan_listen_is_refused_without_its_opt_in() raises:
    """Proves: each spelling of a wildcard `--lan-listen` is refused with the exact text naming it, and a LAN listener of one interface is taken."""
    var spellings = List[String]()
    spellings.append("0.0.0.0:3")
    spellings.append("[::]:3")
    spellings.append("[::ffff:0.0.0.0]:3")
    for i in range(len(spellings)):
        var listen = _Listen()
        listen.lan_listen = Optional[String](spellings[i])
        assert_equal(listen.refusal(), _lan_text(spellings[i]), spellings[i])
    var one = _Listen()
    one.lan_listen = Optional[String]("192.0.2.7:3")
    one.check()
    one.lan_listen = Optional[String]("[::ffff:192.0.2.7]:3")
    one.check()


# Catches: a wildcard bind whose certificate names no address a daemon dials, an opt-in that takes a wildcard `--lan-address`, and an opt-in that
# refuses the address of one interface.
def test_a_wildcard_lan_listen_with_its_opt_in_is_taken_and_a_wildcard_lan_address_never_is() raises:
    """Proves: with `--lan-listen-wildcard` each spelling of a wildcard `--lan-listen` is taken beside an address of the LAN; a wildcard `--lan-address`
    (each spelling) is refused whatever else is given, with the exact text naming it; an address of one interface with the opt-in is taken."""
    var spellings = List[String]()
    spellings.append("0.0.0.0:3")
    spellings.append("[::]:3")
    spellings.append("[::ffff:0.0.0.0]:3")
    for i in range(len(spellings)):
        var listen = _Listen()
        listen.lan_listen = Optional[String](spellings[i])
        listen.lan_wildcard = True
        listen.lan_address = Optional[String]("192.0.2.7")
        listen.check()
    var interface = _Listen()
    interface.lan_listen = Optional[String]("192.0.2.7:3")
    interface.lan_wildcard = True
    interface.lan_address = Optional[String]("192.0.2.9")
    interface.check()

    var addresses = List[String]()
    addresses.append("0.0.0.0")
    addresses.append("::")
    addresses.append("::ffff:0.0.0.0")
    for i in range(len(addresses)):
        var listen = _Listen()
        listen.lan_listen = Optional[String]("0.0.0.0:3")
        listen.lan_wildcard = True
        listen.lan_address = Optional[String](addresses[i])
        assert_equal(listen.refusal(), _lan_address_text(addresses[i]), addresses[i])
    var mapped = _Listen()
    mapped.lan_listen = Optional[String]("192.0.2.7:3")
    mapped.lan_wildcard = True
    mapped.lan_address = Optional[String]("::ffff:192.0.2.8")
    mapped.check()


# Catches: a bad name that stops the start only at the certificate's signing with a text that does not name the flag, or one that is taken and makes a
# certificate no daemon can check.
def test_a_lan_name_that_is_no_dns_name_is_refused_with_its_reason() raises:
    """Proves: each kind of name that is no DNS name (empty, trailing dot, wildcard, IPv4, IPv6, over 253 bytes, empty label, label over 63 bytes, label
    starting or ending with `-`, uppercase, underscore) is refused with `--lan-name "<name>": <reason>` in full; the longest valid name and `a-1.b`
    are taken."""
    var long_label = String("a") * 64
    var long_name = String("a") * 62 + "." + String("a") * 62 + "." + String("a") * 62 + "." + String("a") * 62 + ".com"
    var names = List[String]()
    var reasons = List[String]()
    names.append("")
    reasons.append("is empty")
    names.append("coordinator.example.com.")
    reasons.append("has a trailing dot; write the name without it")
    names.append("*.example.com")
    reasons.append("is a wildcard; name each host")
    names.append("192.0.2.7")
    reasons.append("is an IP address; --lan-address or --lan-listen names the address")
    names.append("2001:db8::1")
    reasons.append("is an IP address; --lan-address or --lan-listen names the address")
    names.append(long_name)
    reasons.append("is longer than 253 bytes")
    names.append("a..example.com")
    reasons.append("has an empty label")
    names.append(".example.com")
    reasons.append("has an empty label")
    names.append(long_label)
    reasons.append("has a label longer than 63 bytes")
    names.append("a.-b.example.com")
    reasons.append("has a label that starts or ends with '-'")
    names.append("a-.example.com")
    reasons.append("has a label that starts or ends with '-'")
    names.append("Coordinator.example.com")
    reasons.append(_CHARACTER)
    names.append("a_b.example.com")
    reasons.append(_CHARACTER)
    for i in range(len(names)):
        var listen = _Listen()
        listen.lan_listen = Optional[String]("192.0.2.7:3")
        listen.lan_names.append(names[i])
        assert_equal(listen.refusal(), _name_text(names[i], reasons[i]), names[i])
        var refusal = lan_name_refusal(names[i])
        assert_true(Bool(refusal), names[i])
        assert_equal(refusal.value(), reasons[i], names[i])

    var longest = String("a") * 63 + "." + String("a") * 63 + "." + String("a") * 63 + "." + String("a") * 61
    assert_equal(longest.byte_length(), 253)
    var taken = _Listen()
    taken.lan_listen = Optional[String]("192.0.2.7:3")
    taken.lan_names.append(longest)
    taken.lan_names.append("a-1.b")
    taken.lan_names.append("coordinator.internal.example.com")
    taken.check()
    assert_false(Bool(lan_name_refusal(longest)))


# Catches: a check that stops at the first name, or that judges the names after the addresses they belong to.
def test_the_first_bad_lan_name_is_the_one_named() raises:
    """Proves: among several names the first that is no DNS name is the refusal, and a wildcard LAN address is refused before a bad name."""
    var listen = _Listen()
    listen.lan_listen = Optional[String]("192.0.2.7:3")
    listen.lan_names.append("good.example.com")
    listen.lan_names.append("Bad.example.com")
    listen.lan_names.append("*.example.com")
    assert_equal(listen.refusal(), _name_text("Bad.example.com", _CHARACTER))
    listen.lan_wildcard = True
    listen.lan_address = Optional[String]("0.0.0.0")
    assert_equal(listen.refusal(), _lan_address_text("0.0.0.0"))


# Catches: a health listener, which answers with no token and no TLS, bound on every interface without anyone asking; a check that refuses the address
# of the overlay interface the edge checks `/readyz` at; an opt-in that takes one spelling only.
def test_a_wildcard_health_listen_needs_its_opt_in_and_one_interface_does_not() raises:
    """Proves: each spelling of a wildcard `--health-listen` is refused with the exact text naming it and taken with `--health-listen-wildcard`; loopback
    (the whole of 127.0.0.0/8, `::1`, a loopback IPv4 address written as IPv6) and the address of one interface of either family are taken with and without
    the opt-in."""
    var wildcards = List[String]()
    wildcards.append("0.0.0.0:9")
    wildcards.append("[::]:9")
    wildcards.append("[::ffff:0.0.0.0]:9")
    for i in range(len(wildcards)):
        var listen = _Listen()
        listen.health_listen = Optional[String](wildcards[i])
        assert_equal(listen.refusal(), _health_text(wildcards[i]), wildcards[i])
        listen.health_wildcard = True
        listen.check()
    var taken = List[String]()
    taken.append("127.0.0.1:9")
    taken.append("127.255.0.1:9")
    taken.append("[::1]:9")
    taken.append("[::ffff:127.0.0.1]:9")
    taken.append("198.51.100.7:8446")
    taken.append("192.0.2.1:9")
    taken.append("[2001:db8::1]:9")
    for i in range(len(taken)):
        var listen = _Listen()
        listen.health_listen = Optional[String](taken[i])
        listen.check()
        listen.health_wildcard = True
        listen.check()


# Catches: a check order that reports a later flag's refusal before an earlier one's, which changes the text an operator fixes first.
def test_the_checks_run_in_the_order_private_lan_address_name_health() raises:
    """Proves: with every listen flag wrong at once the refusals come in the order private, LAN listener, LAN address, LAN name, health, each after the
    one before is fixed."""
    var listen = _Listen()
    listen.private_listen = String("0.0.0.0:2")
    listen.lan_listen = Optional[String]("0.0.0.0:3")
    listen.lan_address = Optional[String]("0.0.0.0")
    listen.lan_names.append("Bad")
    listen.health_listen = Optional[String]("0.0.0.0:9")
    assert_equal(listen.refusal(), _private_text("0.0.0.0:2"))
    listen.private_wildcard = True
    assert_equal(listen.refusal(), _lan_text("0.0.0.0:3"))
    listen.lan_wildcard = True
    assert_equal(listen.refusal(), _lan_address_text("0.0.0.0"))
    listen.lan_address = Optional[String]("192.0.2.7")
    assert_equal(listen.refusal(), _name_text("Bad", _CHARACTER))
    listen.lan_names = List[String]()
    assert_equal(listen.refusal(), _health_text("0.0.0.0:9"))
    listen.health_wildcard = True
    listen.check()


def _serve(private_listen: String, extra: List[String]) raises -> ServeFlags:
    """The flags of `serve` with the fewest that parse, `--private-listen` as given, then `extra`."""
    var args = List[String]()
    args.append("--heartbeat-listen")
    args.append("127.0.0.1:0")
    args.append("--private-listen")
    args.append(private_listen)
    args.append("--tls-cert")
    args.append("c")
    args.append("--tls-key")
    args.append("k")
    args.append("--client-ca")
    args.append("a")
    args.append("--oidc-config")
    args.append("o")
    args.append("--database-dsn-file")
    args.append("d")
    args.append("--halt-marker-file")
    args.append("h")
    for i in range(len(extra)):
        args.append(extra[i])
    return serve_flags(args)


# Catches: a wrapper that reads the wrong flag of `ServeFlags`, so the values check passes while the flags are never judged.
def test_the_checks_of_the_flags_of_serve_read_the_listen_flags() raises:
    """Proves: `check_listen` of parsed `serve` flags refuses a wildcard `--private-listen` with the exact text, takes it with
    `--private-listen-wildcard`, refuses a wildcard `--health-listen` and takes it with `--health-listen-wildcard`, and takes the minimal flags."""
    check_listen(_serve("127.0.0.1:0", List[String]()))

    var refused = String()
    var wildcard = _serve("0.0.0.0:2", List[String]())
    try:
        check_listen(wildcard)
    except e:
        refused = e.text.copy()
    assert_equal(refused, _private_text("0.0.0.0:2"))

    var opt_in = List[String]()
    opt_in.append("--private-listen-wildcard")
    check_listen(_serve("0.0.0.0:2", opt_in))

    var health = List[String]()
    health.append("--health-listen")
    health.append("[::]:9")
    refused = String()
    var unopted = _serve("127.0.0.1:0", health)
    try:
        check_listen(unopted)
    except e:
        refused = e.text.copy()
    assert_equal(refused, _health_text("[::]:9"))
    health.append("--health-listen-wildcard")
    check_listen(_serve("127.0.0.1:0", health))


# Catches: a name given to both flags that the certificate names twice, or names that come out in another order than the flags gave them.
def test_the_dns_names_are_the_server_names_then_each_lan_name_not_among_them() raises:
    """Proves: `--server-name` in order, then each `--lan-name` that is not already named, a name given to both once; no names give none."""
    var servers = List[String]()
    servers.append("localhost")
    servers.append("coordinator")
    var lans = List[String]()
    lans.append("coordinator.internal.example.com")
    lans.append("localhost")
    lans.append("a.b")
    lans.append("a.b")
    assert_equal(_joined(server_dns_names(servers, lans)), "localhost,coordinator,coordinator.internal.example.com,a.b")
    assert_equal(_joined(server_dns_names(servers, List[String]())), "localhost,coordinator")
    assert_equal(_joined(server_dns_names(List[String](), lans)), "coordinator.internal.example.com,localhost,a.b")
    assert_equal(len(server_dns_names(List[String](), List[String]())), 0)


# Catches: a certificate that names the wildcard the listener binds, one that names the listener's address while `--lan-address` is given, and an IPv4
# address named as its IPv6 spelling, which no daemon dialing the IPv4 address matches.
def test_the_server_ips_are_the_lan_address_else_the_address_of_the_lan_listen_as_ipv4_when_it_is() raises:
    """Proves: `--lan-address` when given (the address of `--lan-listen` ignored), else the address of `--lan-listen`; an IPv4 address written as IPv6 is
    the IPv4 address; an IPv6 address stays IPv6; with neither there are none."""
    var listen = Optional[String]("192.0.2.7:3")
    var address = Optional[String]("192.0.2.9")
    assert_equal(_text_of(server_ips(address, listen)), "192.0.2.9")
    assert_equal(_text_of(server_ips(Optional[String](), listen)), "192.0.2.7")
    assert_equal(_text_of(server_ips(Optional[String](), Optional[String]("[::ffff:192.0.2.7]:3"))), "192.0.2.7")
    assert_equal(_text_of(server_ips(Optional[String]("::ffff:192.0.2.8"), Optional[String]("0.0.0.0:3"))), "192.0.2.8")
    assert_equal(_text_of(server_ips(Optional[String](), Optional[String]("[2001:db8::7]:3"))), "2001:db8::7")
    assert_equal(_text_of(server_ips(Optional[String]("2001:db8::8"), Optional[String]())), "2001:db8::8")
    assert_equal(len(server_ips(Optional[String](), Optional[String]())), 0)
    var ips = server_ips(Optional[String](), listen)
    assert_true(ips[0].is_v4())


# Catches: an address that is no address read as "none", so the certificate is made without the address the daemons dial.
def test_an_address_text_that_is_no_address_is_an_error_not_an_empty_list() raises:
    """Proves: a `--lan-address` that is no IP address and a `--lan-listen` that is no socket address are an io `StartError` with a text naming the flag."""
    var why = String()
    try:
        _ = server_ips(Optional[String]("not-an-ip"), Optional[String]())
    except e:
        why = e.text.copy()
    assert_equal(why, "--lan-address: not-an-ip is not an IP address")
    why = String()
    try:
        _ = server_ips(Optional[String](), Optional[String]("192.0.2.7"))
    except e:
        why = e.text.copy()
    assert_equal(why, "--lan-listen: 192.0.2.7 is not a socket address")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
