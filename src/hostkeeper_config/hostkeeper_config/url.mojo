# =============================================================================
# url.mojo -- the URLs the two files hold, checked without a URL library.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/url.rs: a scheme, a host, an
# optional port and an optional path, each in a small grammar. Nothing here
# resolves or fetches. Internal to the package: the daemon config and the
# manifest's health URL call it.
# =============================================================================

from hostkeeper_config._text import all_digits, find_byte, is_alnum, parse_u64, rfind_byte, slice, tail
from hostkeeper_config.ip import IpAddr

comptime _PORT_PLACEHOLDER = "{port}"


struct _UrlError(Copyable, Movable, Writable):
    """Why a text is no URL of the grammar: the reason, as a phrase after the URL."""

    var reason: String
    """The phrase."""

    def __init__(out self, reason: String):
        self.reason = reason.copy()

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.reason)


struct _Parts(Copyable, Movable):
    """A URL taken apart."""

    var scheme: String
    """What comes before `://`."""
    var host: String
    """A DNS name, an IPv4 literal, or an IPv6 address in brackets."""
    var port: Optional[String]
    """The text after the last `:` of the authority: digits, or the placeholder."""

    def __init__(out self, scheme: String, host: String, port: Optional[String]):
        self.scheme = scheme.copy()
        self.host = host.copy()
        self.port = port.copy()


def _is_host(host: String) -> Bool:
    """Whether `host` is a DNS name or an IPv4 literal (letters, digits, `.` and `-`), or an IPv6 address in brackets that parses as one."""
    var bytes = host.as_bytes()
    var named = len(bytes) > 0
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if not (is_alnum(byte) or byte == 46 or byte == 45):
            named = False
    if named:
        return True
    if host.startswith("[") and host.endswith("]"):
        return Bool(IpAddr.parse_v6(slice(host, 1, host.byte_length() - 1)))
    return False


def _is_port(port: String, placeholder: Bool) -> Bool:
    """Whether `port` is 1 to 65535 in digits, or the placeholder when `placeholder` allows it."""
    if all_digits(port):
        var number = parse_u64(port)
        if number and number.value() != 0 and number.value() <= 65535:
            return True
    return placeholder and port == _PORT_PLACEHOLDER


def _is_path(path: String) -> Bool:
    """Whether `path` is a URL path (RFC 3986 `path-abempty`): `/`, the unreserved characters, the sub-delimiters, `:` and `@`, and `%` only as the start of an escape of two hex digits. No query, fragment, white space, `{` or `}`."""
    var bytes = path.as_bytes()
    var allowed = String("/-._~!$&'()*+,;=:@%").as_bytes()
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        var good = is_alnum(byte)
        for j in range(len(allowed)):
            if Int(allowed[j]) == byte:
                good = True
        if not good:
            return False
        if byte == 37:
            if i + 2 >= len(bytes):
                return False
            for j in range(i + 1, i + 3):
                var digit = Int(bytes[j])
                if not (digit >= 48 and digit <= 57) and not (digit >= 65 and digit <= 70) and not (digit >= 97 and digit <= 102):
                    return False
    return True


def _url_parts(text: String, placeholder: Bool) raises _UrlError -> _Parts:
    """Takes `text` apart as `<scheme>://<host>[:<port>][/<path>]`, or says why it is not one. No user name, query or fragment is accepted. `placeholder` lets the port be `{port}`."""
    var split = text.find("://").or_else(-1)
    if split < 0:
        raise _UrlError("has no `://`")
    var scheme = slice(text, 0, split)
    var rest = tail(text, split + 3)
    var slash = find_byte(rest, 47)
    var authority = rest.copy()
    var path = String()
    if slash >= 0:
        authority = slice(rest, 0, slash)
        path = tail(rest, slash)
    # The port follows the last `:` outside an IPv6 literal's brackets.
    var host = authority.copy()
    var port = Optional[String]()
    var colon = rfind_byte(authority, 58)
    if colon >= 0:
        var after = tail(authority, colon + 1)
        if find_byte(after, 93) < 0:
            host = slice(authority, 0, colon)
            port = Optional[String](after^)
    if not _is_host(host):
        raise _UrlError("has no host, or a host outside letters, digits, `.`, `-` and an IPv6 literal")
    if port and not _is_port(port.value(), placeholder):
        raise _UrlError("has a port that is not 1 to 65535")
    if not _is_path(path):
        raise _UrlError(
            "has a path outside the characters of a URL path or a `%` without two hex digits, or a query or fragment"
        )
    return _Parts(scheme, host, port)
