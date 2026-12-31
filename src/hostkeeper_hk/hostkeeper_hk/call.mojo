# =============================================================================
# call.mojo -- the one call of a method.
# =============================================================================
#
# The port of crates/hostkeeper-hk/src/call.rs: the checks of the global
# flags, the credential, the POST to the coordinator's gateway, and what the
# answer is: printed, or an exit code and a reason.
# =============================================================================

from std.os import stat

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd

from hostkeeper_hk.args import Given, Globals
from hostkeeper_hk.body import build, read_file, read_path, read_stdin
from hostkeeper_hk.command import Command
from hostkeeper_hk.encode import seconds
from hostkeeper_hk.send import Request, send
from hostkeeper_hk.table import exit_of, is_hold
from hostkeeper_hk.text import (
    find_byte,
    ends_with,
    find_bytes,
    is_alnum,
    is_digit,
    is_hex,
    is_lower,
    is_upper,
    slice_text,
    starts_with,
    strip_prefix,
    strip_suffix,
    text_of,
    trim,
    visible,
)
from hostkeeper_hk.world import PROGRAM, Stop, World


def is_endpoint(text: String) -> Bool:
    """Whether `text` is `https://<host>[:<port>]` with an optional `/` at
    the end: a name or an address of letters, digits, `.` and `-`, or an IPv6
    address in brackets, and no path."""
    if not starts_with(text, "https://"):
        return False
    var rest = strip_suffix(strip_prefix(text, "https://"), "/")
    var b = rest.as_bytes()
    var host_len = 0
    if len(b) > 0 and b[0] == UInt8(ord("[")):
        var close = find_byte(rest, UInt8(ord("]")))
        if close <= 1:
            return False
        for i in range(1, close):
            if not (is_hex(b[i]) or b[i] == UInt8(ord(":")) or b[i] == UInt8(ord("."))):
                return False
        host_len = close + 1
    else:
        while host_len < len(b) and (
            is_alnum(b[host_len]) or b[host_len] == UInt8(ord(".")) or b[host_len] == UInt8(ord("-"))
        ):
            host_len += 1
        if host_len == 0:
            return False
    if host_len == len(b):
        return True
    if b[host_len] != UInt8(ord(":")):
        return False
    var port = len(b) - host_len - 1
    if port < 1 or port > 5:
        return False
    for i in range(host_len + 1, len(b)):
        if not is_digit(b[i]):
            return False
    return True


def total_secs(timeout: Int, hold_text: String) -> Int:
    """The seconds a call may take in all: `timeout`, and, when the request's
    hold is a whole number of seconds (1 to 999999, with one pair of quotes
    at most around it), the hold too."""
    return timeout + seconds(strip_suffix(strip_prefix(hold_text, '"'), '"'))


def _after(text: Span[UInt8, _], needle: String) -> Optional[String]:
    """What is left of `text` after the first `needle`."""
    var at = find_bytes(text, needle)
    if at < 0:
        return None
    return String(unsafe_from_utf8=text[at + needle.byte_length() :])


def refusal(body: List[UInt8]) -> Optional[Tuple[String, String]]:
    """`{"code":"<CODE>","reason":"<reason>"}`, the gateway's error body: the
    code and the reason as written."""
    var text = text_of(Span(body))
    var head = '{"code":"'
    if not starts_with(text, head):
        return None
    var rest = strip_prefix(text, head)
    var b = rest.as_bytes()
    var n = 0
    while n < len(b) and (is_upper(b[n]) or b[n] == UInt8(ord("_"))):
        n += 1
    if n == 0:
        return None
    var code = slice_text(rest, 0, n)
    var tail = slice_text(rest, n, len(b))
    var mid = '","reason":"'
    if not starts_with(tail, mid):
        return None
    var after = strip_prefix(tail, mid)
    if not ends_with(after, '"}'):
        return None
    return (code^, strip_suffix(after, '"}'))


def is_reason(reason: String) -> Bool:
    """Whether `reason` is a token of `[a-z0-9_]{1,64}`."""
    var b = reason.as_bytes()
    if len(b) < 1 or len(b) > 64:
        return False
    for c in b:
        if not (is_lower(c) or is_digit(c) or c == UInt8(ord("_"))):
            return False
    return True


def private(path: String) raises Stop:
    """Refuses a token file that group or others may read. A relative path
    is looked at as `./<path>`, so that an empty one is the current
    directory."""
    var at = path if starts_with(path, "/") else "./" + path
    var mode: Int
    try:
        mode = Int(stat(at).st_mode)
    except:
        raise Stop.usage("cannot read the mode of --token-file " + path)
    if mode & 0o044 != 0:
        raise Stop.usage(
            "--token-file "
            + path
            + " may be read by its group or others; make it 0600"
        )


def percent(text: String) -> String:
    """The percent-encoding of `text`, byte by byte: letters, digits, `.`,
    `_`, `~` and `-` as they are."""
    comptime HEX = "0123456789ABCDEF"
    var out = String()
    for b in text.as_bytes():
        if is_alnum(b) or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("~")) or b == UInt8(ord("-")):
            out += chr(Int(b))
        else:
            out += "%"
            out += chr(Int(HEX.as_bytes()[Int(b >> 4)]))
            out += chr(Int(HEX.as_bytes()[Int(b & 0xF)]))
    return out^


def _web_roots(w: World) -> Optional[String]:
    """The roots the runner's token request is trusted by: the world's, or
    komira's bundled public roots (`None`)."""
    if w.web_trust.byte_length() > 0:
        return w.web_trust
    return None


def _oidc(w: World, audience: String, timeout: Int) raises Stop -> String:
    """A fresh ID token of the GitHub Actions runner, for the audience
    `--github-oidc-audience` names; `::add-mask::<token>` is printed on
    stdout before the token is used."""
    var url = w.oidc_url
    var request = w.oidc_token
    if url.byte_length() == 0 or request.byte_length() == 0:
        raise Stop.fail(
            "--github-oidc-audience needs the job to have id-token: write: the runner set no "
            "ACTIONS_ID_TOKEN_REQUEST_URL and ACTIONS_ID_TOKEN_REQUEST_TOKEN"
        )
    if not starts_with(url, "https://"):
        raise Stop.fail("ACTIONS_ID_TOKEN_REQUEST_URL is not an https URL")
    if not visible(url) or not visible(request):
        raise Stop.fail(
            "the runner set ACTIONS_ID_TOKEN_REQUEST_URL or ACTIONS_ID_TOKEN_REQUEST_TOKEN with "
            "a character that is not visible ASCII"
        )
    var separator = "&" if find_byte(url, UInt8(ord("?"))) >= 0 else "?"
    var full = url + separator + "audience=" + percent(audience)
    var roots = _web_roots(w)
    var status: Int
    var body: List[UInt8]
    try:
        var answer = send(full, Request.get(request), roots, timeout, timeout)
        status = answer.status
        body = answer.body.copy()
    except e:
        raise Stop.fail("the runner's token request failed (" + String(e) + ")")
    if status != 200:
        raise Stop.fail(
            "the runner's token request was answered HTTP " + String(status)
        )
    var after = _after(Span(body), '"value"')
    if not after:
        raise Stop.fail("the runner's token reply has no value")
    var rest = trim(after.value())
    rest = trim(strip_prefix(rest, ":"))
    rest = strip_prefix(rest, '"')
    var end = find_byte(rest, UInt8(ord('"')))
    var token = slice_text(rest, 0, end if end >= 0 else rest.byte_length())
    if end < 0 or not visible(token):
        raise Stop.fail("the runner's token reply has no value that is a token")
    w.out("::add-mask::" + token + "\n")
    return token^


def credential(w: World, globals: Globals) raises Stop -> String:
    """The bearer token, from exactly one of `--token-file`, `--token-stdin`
    and `--github-oidc-audience`."""
    var given = 0
    if globals.token_file:
        given += 1
    if globals.token_stdin:
        given += 1
    if globals.audience:
        given += 1
    if given != 1:
        raise Stop.usage(
            "a call needs exactly one of --token-file, --token-stdin and --github-oidc-audience"
        )
    if globals.audience:
        return _oidc(w, globals.audience.value(), globals.timeout_secs())
    var token: String
    if globals.token_file:
        var path = globals.token_file.value()
        private(path)
        token = read_file(path, "the token")
    else:
        token = read_stdin(w, "the token")
    if not visible(token):
        raise Stop.usage(
            "the token is empty or holds a character that is not visible ASCII"
        )
    return token^


def _older(
    w: World, endpoint: String, roots: Optional[String], timeout: Int
) -> Bool:
    """After a call refused `invalid_request`: whether the coordinator is
    older than this `hk`, said on stderr when it is. One more call,
    `GET /v1/version?at_least=<this release>` with no token: `409` says it is
    older and which version it runs, `404` is a coordinator before that
    route. Anything else leaves the refusal as it was."""
    var plus = find_byte(w.stamp, UInt8(ord("+")))
    var want = slice_text(w.stamp, 0, plus if plus >= 0 else w.stamp.byte_length())
    if want.byte_length() == 0:
        return False
    var status: Int
    var body: List[UInt8]
    try:
        var answer = send(
            endpoint + "/v1/version?at_least=" + want,
            Request.get(String()),
            roots,
            timeout,
            timeout,
        )
        status = answer.status
        body = answer.body.copy()
    except:
        return False
    var now = String()
    var after = _after(Span(body), '"version":"')
    if after:
        var rest = after.value()
        var end = find_byte(rest, UInt8(ord('"')))
        if end >= 0 and visible(slice_text(rest, 0, end)):
            now = slice_text(rest, 0, end)
    var name = String(PROGRAM)
    if status == 409 and now.byte_length() > 0:
        w.err(
            name + ": the coordinator is older than this " + name + " (" + want
            + "): it runs " + now + "; update the coordinator, then call again\n"
        )
        return True
    if status == 404:
        w.err(
            name + ": the coordinator is older than this " + name + " (" + want
            + "): it does not say its version; update the coordinator, then call again\n"
        )
        return True
    if status == 200 and now.byte_length() > 0:
        w.err(
            name + ": the coordinator runs " + now + ", not older than this "
            + name + " (" + want + ")\n"
        )
    return False


def deliver(w: World, body: List[UInt8], response_file: Optional[String]) raises Stop:
    """Prints the gateway's answer to stdout, or writes it to
    `--response-file`."""
    var text = body.copy()
    text.append(UInt8(ord("\n")))
    if response_file:
        var path = response_file.value()
        # As Rust's `fs::write`: made when missing (0666 less the umask), and
        # cut to nothing when it is there.
        var file: OwnedFd
        try:
            file = openat(
                at_cwd(),
                path,
                OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE,
                0o666,
            )
        except:
            raise Stop.fail("cannot write --response-file " + path)
        var failed = False
        try:
            _ = write_all_fd(file.raw(), Span(text), path)
        except:
            failed = True
        # The descriptor stays open until the bytes are written.
        _ = file^
        if failed:
            raise Stop.fail("cannot write --response-file " + path)
        return
    try:
        _ = write_all_fd(w.out_fd, Span(text), "stdout")
    except:
        raise Stop.fail("cannot write the answer")


@fieldwise_init
struct Refused(Copyable, Movable):
    """What the gateway refused a call with: its code and reason as it wrote
    them, and the exit code the code maps to."""

    var code: String
    var reason: String
    var status: Int


@fieldwise_init
struct Posted(Copyable, Movable):
    """The answer of a POST: the body of a `200`, or the refusal."""

    var body: List[UInt8]
    var refused: Optional[Refused]


def target_of(globals: Globals) raises Stop -> Tuple[String, String]:
    """`--endpoint` as `https://<host>[:<port>]` with no `/` at the end, and
    the text of `--ca-file`."""
    if not globals.endpoint:
        raise Stop.usage("a call needs --endpoint")
    var endpoint = globals.endpoint.value()
    if not is_endpoint(endpoint):
        raise Stop.usage("--endpoint takes https://<host>[:<port>]")
    if not globals.ca_file:
        raise Stop.usage("a call needs --ca-file")
    var ca_file = globals.ca_file.value()
    var ca = read_path(ca_file)
    if not ca:
        raise Stop.usage("cannot read --ca-file " + ca_file)
    return (strip_suffix(endpoint, "/"), text_of(Span(ca.value())))


def post(
    endpoint: String,
    path: String,
    body: String,
    token: String,
    roots: Optional[String],
    connect_secs: Int,
    total: Int,
) raises Stop -> Posted:
    """The one POST of `body` to `path` of the gateway at `endpoint`: the
    body of its `200`, or what it refused the call with. An answer that is
    neither is a failure."""
    var status: Int
    var answer_body: List[UInt8]
    try:
        var answer = send(
            endpoint + path,
            Request.post_json(body, token),
            roots,
            connect_secs,
            total,
        )
        status = answer.status
        answer_body = answer.body.copy()
    except e:
        raise Stop.fail("no answer from " + endpoint + " (" + String(e) + ")")
    if status == 200:
        return Posted(answer_body^, None)
    var not_gateway = Stop.fail(
        "the answer (HTTP " + String(status) + ") is not the gateway's"
    )
    var found = refusal(answer_body)
    if not found:
        raise not_gateway^
    var code = found.value()[0]
    var exit = exit_of(code)
    if exit < 0:
        raise not_gateway^
    return Posted(List[UInt8](), Refused(code, found.value()[1], exit))


def exchange(
    w: World,
    globals: Globals,
    command: Command,
    given: Given,
    request: Optional[String],
) raises Stop -> List[UInt8]:
    """The body of the gateway's `200` to the call of `command`: checks the
    flags, builds the body, gets the credential and posts. A refusal is said
    on stderr and ends with its exit code."""
    var target = target_of(globals)
    if globals.response_file and globals.response_file.value().byte_length() == 0:
        raise Stop.usage("--response-file needs a path")
    var hold = -1
    for i in range(len(command.fields)):
        if is_hold(command.fields[i]):
            hold = i
            break
    var body = build(w, given, request, hold)
    var token = credential(w, globals)
    var timeout = globals.timeout_secs()
    var roots = Optional[String](target[1])
    var posted = post(
        target[0],
        command.path,
        body.bytes,
        token,
        roots,
        timeout,
        total_secs(timeout, body.hold_text),
    )
    if not posted.refused:
        return posted.body.copy()
    raise said_refused(w, target[0], roots, timeout, posted.refused.value())


def call(
    w: World,
    globals: Globals,
    command: Command,
    given: Given,
    request: Optional[String],
) raises Stop:
    """The one call of `command`: `exchange`, and its answer delivered."""
    var answer = exchange(w, globals, command, given, request)
    deliver(w, answer, globals.response_file)


def said_refused(
    w: World,
    endpoint: String,
    roots: Optional[String],
    timeout: Int,
    refused: Refused,
) -> Stop:
    """Says on stderr what the coordinator at `endpoint` refused a call with:
    its code, and its reason (`coordinator_older` for an `invalid_request` of
    a coordinator older than this `hk`); the stop is the exit code the code
    maps to."""
    w.err(String(PROGRAM) + ": the coordinator answered " + refused.code + "\n")
    var reason = refused.reason
    if reason == "invalid_request" and _older(w, endpoint, roots, timeout):
        reason = "coordinator_older"
    if is_reason(reason):
        w.err("refused: " + reason + "\n")
    return Stop.exit(refused.status)
