# =============================================================================
# test_net_request.mojo -- a store's request (`Fetcher.get_request`) through `NetFetcher` over an in-memory transport:
# redirects, the credential sent to the store's own origin only, and the answer to a `Bearer` token challenge.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/net_request_tests.rs, with the same names, but the three tests of the pure
# readers (`challenges_are_read_and_their_token_urls_built`, `locations_are_resolved_against_the_url_they_came_from`: both are
# test_net_parse.mojo) and `a_request_does_not_show_its_credential` (test_ports.mojo, with the request's own tests).
#
# The Rust `Routes` transport (an answer per URL, in order, a 404 after; a status 0 is no connection; a hook on each open) is
# `_Routes` over a table its copies share. What the transport saw is a list of text, `<url> <Authorization or none>`, so that a
# whole exchange is one comparison. The Rust `on_open` hook is the clock the table holds, moved on each open.
#
# New in the Mojo port: a token response of exactly 64 KiB is read and one byte more is not (Rust tests one far over), a
# challenge that names only a realm, and a redirect to a `Location` that names a user (no origin) is no connection.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.fakes import stamp_at
from hostkeeper_package.net import (
    MAX_TOKEN_BYTES,
    BodyReader,
    NetFetcher,
    ReadError,
    Response,
    Timeouts,
    Transport,
)
from hostkeeper_package.ports import Got, Limit, NetError, Request, Sink, Stop, Url
from hostkeeper_steps.fakes import FakeClock

comptime BLOB = "https://registry.example/v2/app/blobs/sha256:abc"
comptime STORAGE = "https://storage.example/blob/abc"
comptime ORIGIN = "https://registry.example:443"
comptime BEARER = 'Bearer realm="https://registry.example/token",service="reg istry",scope="repository:app:pull"'
comptime TOKEN_URL = "https://registry.example/token?service=reg%20istry&scope=repository%3Aapp%3Apull"


struct _Answer(Copyable, Movable):
    """What the transport answers to one request: a status (0 is no connection), the headers it reads, the body."""

    var status: UInt16
    var location: Optional[String]
    var www_authenticate: Optional[String]
    var body: String

    def __init__(out self, status: UInt16, body: String = ""):
        self.status = status
        self.location = None
        self.www_authenticate = None
        self.body = body.copy()


def _answer(status: UInt16) -> _Answer:
    return _Answer(status)


def _body(text: String) -> _Answer:
    return _Answer(200, text)


def _redirect(status: UInt16, to: String) -> _Answer:
    var out = _Answer(status)
    out.location = Optional[String](to.copy())
    return out^


def _challenge(header: String) -> _Answer:
    var out = _Answer(401)
    out.www_authenticate = Optional[String](header.copy())
    return out^


struct _Net(Movable):
    """An answer per URL, in order (a URL asked more often than it has answers gets a 404), the URL and `Authorization` value
    of every request in order, and a clock to move by 1000 seconds on every open, when there is one."""

    var urls: List[String]
    var queues: List[List[_Answer]]
    var seen: List[String]
    var late: Optional[FakeClock]

    def __init__(out self):
        self.urls = List[String]()
        self.queues = List[List[_Answer]]()
        self.seen = List[String]()
        self.late = None

    def route(mut self, url: String, var answers: List[_Answer]):
        self.urls.append(url.copy())
        self.queues.append(answers^)

    def next(mut self, url: String) -> _Answer:
        for i in range(len(self.urls)):
            if self.urls[i] == url and len(self.queues[i]) > 0:
                var first = self.queues[i][0].copy()
                var rest = List[_Answer]()
                for j in range(1, len(self.queues[i])):
                    rest.append(self.queues[i][j].copy())
                self.queues[i] = rest^
                return first^
        return _answer(404)


struct _Reader(BodyReader, Movable):
    var data: List[UInt8]
    var at: Int

    def __init__(out self, text: String):
        self.data = List[UInt8]()
        var raw = text.as_bytes()
        for i in range(len(raw)):
            self.data.append(raw[i])
        self.at = 0

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        var out = List[UInt8]()
        while len(out) < max and self.at < len(self.data):
            out.append(self.data[self.at])
            self.at += 1
        return out^


struct _Routes(Transport, Copyable, Movable):
    comptime Body = _Reader

    var net: ArcPointer[_Net]

    def __init__(out self, net: ArcPointer[_Net]):
        self.net = net.copy()

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[_Reader]:
        return self.open_with(url, Optional[String](), timeouts)

    def open_with(
        self, url: String, authorization: Optional[String], timeouts: Timeouts
    ) raises NetError -> Response[_Reader]:
        self.net[].seen.append(_pair(url, authorization))
        if self.net[].late:
            self.net[].late.value().advance(1000)
        var next = self.net[].next(url)
        if next.status == 0:
            raise NetError.connect()
        return Response(next.status, None, next.location.copy(), next.www_authenticate.copy(), _Reader(next.body))


struct _OpenOnly(Transport, Copyable, Movable):
    """A transport that knows only `open`: the default `open_with` is the trait's own."""

    comptime Body = _Reader

    def __init__(out self):
        pass

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[_Reader]:
        return Response(UInt16(200), Optional[UInt64](UInt64(2)), None, None, _Reader("ok"))


struct _Collect(Sink, Movable):
    var bytes: String

    def __init__(out self):
        self.bytes = String()

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        pass

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        for i in range(len(bytes)):
            self.bytes += chr(Int(bytes[i]))


struct _Result(Movable):
    """What a request gave the sink, or its error, and what the transport saw."""

    var body: String
    var error: Optional[NetError]
    var seen: List[String]

    def __init__(out self):
        self.body = String()
        self.error = None
        self.seen = List[String]()


def _pair(url: String, authorization: Optional[String]) -> String:
    """The text of one request the transport saw."""
    if authorization:
        return url + " " + authorization.value()
    return url + " none"


def _some(text: String) -> Optional[String]:
    return Optional[String](text.copy())


def _limit(clock: FakeClock) -> Limit:
    return Limit(UInt64(5), stamp_at(clock, clock.mono_secs() + 100))


def _request(url: String, authorization: Optional[String], redirects: UInt32, answer_challenge: Bool) raises -> Request:
    """A request for `url` at the registry's origin."""
    return Request(Url.new(url), authorization.copy(), ORIGIN, redirects, answer_challenge)


def _run_on(var net: _Net, clock: FakeClock, request: Request) raises -> _Result:
    var shared = ArcPointer[_Net](net^)
    var fetcher = NetFetcher(_Routes(shared), clock.copy())
    var sink = _Collect()
    var result = _Result()
    var complete = False
    try:
        var got = fetcher.get_request(request, sink, _limit(clock))
        complete = got == Got.complete()
        result.body = sink.bytes.copy()
    except e:
        result.error = Optional[NetError](e.copy())
    if not result.error:
        assert_true(complete)
    result.seen = shared[].seen.copy()
    return result^


def _run(var net: _Net, request: Request) raises -> _Result:
    """`request` against `net`: what it gave the sink, or its error, and the requests seen."""
    return _run_on(net^, FakeClock(), request)


def _is(result: _Result, expected: NetError) -> Bool:
    return Bool(result.error) and result.error.value() == expected


def _same(got: List[String], want: List[String]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _two(a: String, b: String) -> List[String]:
    var out = _one(a)
    out.append(b)
    return out^


def _three(a: String, b: String, c: String) -> List[String]:
    var out = _two(a, b)
    out.append(c)
    return out^


def _answers(a: _Answer) -> List[_Answer]:
    var out = List[_Answer]()
    out.append(a.copy())
    return out^


def _answers2(a: _Answer, b: _Answer) -> List[_Answer]:
    var out = _answers(a)
    out.append(b.copy())
    return out^


def _token_json(key: String, token: String) -> String:
    return '{"' + key + '":"' + token + '","expires_in":60}'


# Proves the credential is sent to the base origin: the first request carries it exactly, and the body comes back. Catches a
# credential not sent, or sent as another header value.
def test_the_credential_is_sent_to_the_base_origin() raises:
    var net = _Net()
    net.route(BLOB, _answers(_body("bytes")))
    var result = _run(net^, _request(BLOB, _some("Basic dTpz"), 0, False))
    assert_false(Bool(result.error))
    assert_equal(result.body, "bytes")
    _same(result.seen, _one(_pair(BLOB, _some("Basic dTpz"))))


# Proves a transport that only opens still drives the adapter: the default `open_with` ignores the header and calls `open`, and
# the body arrives. Catches a default `open_with` that is missing or refuses.
def test_a_transport_that_only_opens_ignores_the_header() raises:
    var clock = FakeClock()
    var fetcher = NetFetcher(_OpenOnly(), clock.copy())
    var sink = _Collect()
    var got = fetcher.get_request(_request(BLOB, _some("Basic x"), 0, False), sink, _limit(clock))
    assert_true(got == Got.complete())
    assert_equal(sink.bytes, "ok")


# Proves a redirect inside the base origin keeps the credential, and a relative `Location` is resolved against the URL it came
# from: an absolute path, a path relative to the directory, a scheme-relative URL on the base origin, and an absolute one with
# a fragment and the origin in other case all keep the header, and the next request is for the resolved URL. Catches the
# credential dropped by a same-origin redirect, or a relative `Location` not resolved.
def test_a_redirect_inside_the_base_origin_keeps_the_credential() raises:
    var locations = List[String]()
    var expected = List[String]()
    locations.append("/v2/other/blob")
    expected.append("https://registry.example/v2/other/blob")
    locations.append("next/blob")
    expected.append("https://registry.example/v2/app/blobs/next/blob")
    locations.append("//registry.example/x")
    expected.append("https://registry.example/x")
    locations.append("https://REGISTRY.example:443/y#frag")
    expected.append("https://REGISTRY.example:443/y")
    for i in range(len(locations)):
        var net = _Net()
        net.route(BLOB, _answers(_redirect(307, locations[i])))
        net.route(expected[i], _answers(_body("after")))
        var result = _run(net^, _request(BLOB, _some("Basic dTpz"), 3, False))
        assert_false(Bool(result.error), locations[i])
        assert_equal(result.body, "after")
        _same(result.seen, _two(_pair(BLOB, _some("Basic dTpz")), _pair(expected[i], _some("Basic dTpz"))))


# Proves the credential is never sent to another origin: after a redirect to the storage host no request carries it, and a
# further redirect back to the base origin does not bring it back. Catches a credential leaked to the storage host, or added
# again on the way back.
def test_the_credential_is_dropped_at_another_origin_and_never_added_back() raises:
    var back = "https://registry.example/v2/app/blobs/again"
    var net = _Net()
    net.route(BLOB, _answers(_redirect(302, STORAGE)))
    net.route(STORAGE, _answers(_redirect(301, back)))
    net.route(back, _answers(_body("late")))
    var result = _run(net^, _request(BLOB, _some("Bearer t0k"), 3, False))
    assert_equal(result.body, "late")
    _same(
        result.seen,
        _three(_pair(BLOB, _some("Bearer t0k")), _pair(STORAGE, Optional[String]()), _pair(back, Optional[String]())),
    )


# Proves a redirect to a URL that is not `https://` is not followed: `http://`, another scheme and a file URL are no
# connection, and nothing is requested after. Catches a redirect off HTTPS being followed.
def test_a_redirect_to_anything_but_https_is_no_connection() raises:
    var locations = List[String]()
    locations.append("http://registry.example/x")
    locations.append("ftp://registry.example/x")
    locations.append("file:///etc/passwd")
    locations.append("//user@registry.example/x")
    for i in range(len(locations)):
        var net = _Net()
        net.route(BLOB, _answers(_redirect(302, locations[i])))
        var result = _run(net^, _request(BLOB, _some("Basic x"), 3, False))
        assert_true(_is(result, NetError.connect()), locations[i])
        assert_equal(len(result.seen), 1)


def _chain(second: String, third: String) -> _Net:
    var net = _Net()
    net.route(BLOB, _answers(_redirect(301, second)))
    net.route(second, _answers(_redirect(308, third)))
    net.route(third, _answers(_body("end")))
    return net^


# Proves the redirect count is followed exactly and the next redirect is its status: a count of 2 follows two redirects and
# gives the body, a count of 1 stops at the second redirect's status, a count of 0 at the first; a `Location` with a status
# that is not a redirect (300, 304, 500) and a redirect without a `Location` are statuses. Catches a count off by one, and a
# response that is not a redirect being followed.
def test_redirects_are_followed_up_to_the_count_and_the_next_is_the_status() raises:
    var second = "https://registry.example/second"
    var third = "https://registry.example/third"
    var two = _run(_chain(second, third), _request(BLOB, None, 2, False))
    assert_equal(two.body, "end")
    assert_equal(len(two.seen), 3)
    var one = _run(_chain(second, third), _request(BLOB, None, 1, False))
    assert_true(_is(one, NetError.status(308)))
    assert_equal(len(one.seen), 2)
    var none = _run(_chain(second, third), _request(BLOB, None, 0, False))
    assert_true(_is(none, NetError.status(301)))
    assert_equal(len(none.seen), 1)
    var statuses = List[UInt16]()
    statuses.append(300)
    statuses.append(304)
    statuses.append(500)
    for i in range(len(statuses)):
        var net = _Net()
        net.route(BLOB, _answers(_redirect(statuses[i], second)))
        var result = _run(net^, _request(BLOB, None, 3, False))
        assert_true(_is(result, NetError.status(statuses[i])), String(statuses[i]))
        assert_equal(len(result.seen), 1)
    var bare = _Net()
    bare.route(BLOB, _answers(_answer(302)))
    assert_true(_is(_run(bare^, _request(BLOB, None, 3, False)), NetError.status(302)))


# Proves a `Bearer` challenge on the base origin is answered once: the realm is asked with service and scope percent-encoded
# and with the basic credential, and the blob again with `Bearer <token>`; the `access_token` key is read as the `token` key
# is. Catches a challenge not answered, answered with the wrong query, without the basic credential, or a retry sent without
# the token.
def test_a_bearer_challenge_on_the_base_origin_is_answered_once() raises:
    var keys = List[String]()
    keys.append("token")
    keys.append("access_token")
    for i in range(len(keys)):
        var net = _Net()
        net.route(BLOB, _answers2(_challenge(BEARER), _body("blob")))
        net.route(TOKEN_URL, _answers(_body(_token_json(keys[i], "abc.def"))))
        var result = _run(net^, _request(BLOB, _some("Basic dTpz"), 3, True))
        assert_equal(result.body, "blob")
        _same(
            result.seen,
            _three(
                _pair(BLOB, _some("Basic dTpz")),
                _pair(TOKEN_URL, _some("Basic dTpz")),
                _pair(BLOB, _some("Bearer abc.def")),
            ),
        )


# Proves a challenge that names only a realm asks the realm itself, with no query. Catches a `?` or an empty query added to a
# realm that has no service and no scope.
def test_a_challenge_with_only_a_realm_asks_the_realm_itself() raises:
    var net = _Net()
    net.route(BLOB, _answers2(_challenge('Bearer realm="https://registry.example/token"'), _body("blob")))
    net.route("https://registry.example/token", _answers(_body('{"token":"t"}')))
    var result = _run(net^, _request(BLOB, None, 3, True))
    assert_equal(result.body, "blob")
    _same(
        result.seen,
        _three(_pair(BLOB, Optional[String]()), _pair("https://registry.example/token", Optional[String]()), _pair(BLOB, _some("Bearer t"))),
    )


# Proves the challenge is answered once and anonymously for an anonymous store: no credential is sent to the realm, a second
# 401 stands (the token is not asked for again), and a redirect to the storage host after the retry drops the token. Catches a
# second challenge being answered, a token asked for with a credential it should not carry, or a bearer token kept across
# origins.
def test_the_challenge_is_answered_once_anonymously_and_the_token_goes_no_further() raises:
    var twice = _Net()
    twice.route(BLOB, _answers2(_challenge(BEARER), _challenge(BEARER)))
    twice.route(TOKEN_URL, _answers2(_body('{"token":"t"}'), _body('{"token":"u"}')))
    var result = _run(twice^, _request(BLOB, None, 3, True))
    assert_true(_is(result, NetError.status(401)))
    _same(
        result.seen,
        _three(_pair(BLOB, Optional[String]()), _pair(TOKEN_URL, Optional[String]()), _pair(BLOB, _some("Bearer t"))),
    )

    var stored = _Net()
    stored.route(BLOB, _answers2(_challenge(BEARER), _redirect(307, STORAGE)))
    stored.route(TOKEN_URL, _answers(_body('{"token":"t"}')))
    stored.route(STORAGE, _answers(_body("stored")))
    var after = _run(stored^, _request(BLOB, None, 3, True))
    assert_equal(after.body, "stored")
    assert_equal(len(after.seen), 4)
    assert_equal(after.seen[3], _pair(STORAGE, Optional[String]()))


# Proves a challenge that may not be answered leaves the 401 and asks nothing more: a realm on another origin, another port
# or over http; a store that answers none; a bearer credential already sent; a challenge that is not `Bearer`, has no realm,
# has no parameters, or is absent; and a challenge from another origin than the store's after a redirect. Catches a token
# fetched from a host the store did not name, and a challenge answered when it must not be.
def test_a_challenge_that_may_not_be_answered_leaves_the_401() raises:
    var names = List[String]()
    var headers = List[Optional[String]]()
    var answerable = List[Bool]()
    var credentials = List[Optional[String]]()
    names.append("a realm on another origin")
    headers.append(_some('Bearer realm="https://auth.example/token",service="s"'))
    answerable.append(True)
    credentials.append(None)
    names.append("a realm on another port")
    headers.append(_some('Bearer realm="https://registry.example:8443/token"'))
    answerable.append(True)
    credentials.append(None)
    names.append("a realm over http")
    headers.append(_some('Bearer realm="http://registry.example/token"'))
    answerable.append(True)
    credentials.append(None)
    names.append("a store that answers none")
    headers.append(_some(BEARER))
    answerable.append(False)
    credentials.append(None)
    names.append("a bearer credential already sent")
    headers.append(_some(BEARER))
    answerable.append(True)
    credentials.append(_some("Bearer old"))
    names.append("a basic challenge")
    headers.append(_some('Basic realm="registry"'))
    answerable.append(True)
    credentials.append(None)
    names.append("a challenge with no realm")
    headers.append(_some('Bearer service="s"'))
    answerable.append(True)
    credentials.append(None)
    names.append("a scheme with no parameters")
    headers.append(_some("Bearer"))
    answerable.append(True)
    credentials.append(None)
    names.append("no header")
    headers.append(None)
    answerable.append(True)
    credentials.append(None)
    for i in range(len(names)):
        var first = _answer(401)
        first.www_authenticate = headers[i].copy()
        var net = _Net()
        net.route(BLOB, _answers(first))
        var result = _run(net^, _request(BLOB, credentials[i], 3, answerable[i]))
        assert_true(_is(result, NetError.status(401)), names[i])
        assert_equal(len(result.seen), 1, names[i])
    var moved = _Net()
    moved.route(BLOB, _answers(_redirect(302, STORAGE)))
    moved.route(STORAGE, _answers(_challenge(BEARER)))
    var result = _run(moved^, _request(BLOB, None, 3, True))
    assert_true(_is(result, NetError.status(401)))
    assert_equal(len(result.seen), 2)


def _padded_token(total: Int) -> String:
    """A JSON object with a `token` and a pad of `x`, exactly `total` bytes long."""
    var head = String('{"token":"t","pad":"')
    var tail = String('"}')
    var text = head.copy()
    for _ in range(total - head.byte_length() - tail.byte_length()):
        text += "x"
    return text + tail


# Proves a token response that is not a token leaves the 401: a failing status, a redirect, JSON without a usable token, a
# token that is a number, empty, or has a space, text that is not JSON, and a body of 64 KiB and one byte; one of exactly
# 64 KiB is read and its token used; a token request that gets no connection is that error. Catches a token response trusted
# when it is not one, and a limit off by one.
def test_a_token_response_that_is_not_a_token_leaves_the_401() raises:
    var names = List[String]()
    var responses = List[_Answer]()
    names.append("a 500")
    responses.append(_answer(500))
    names.append("a redirect")
    responses.append(_redirect(302, STORAGE))
    names.append("no token")
    responses.append(_body('{"expires_in":5}'))
    names.append("a number")
    responses.append(_body('{"token":5}'))
    names.append("an empty token")
    responses.append(_body('{"token":""}'))
    names.append("a token with a space")
    responses.append(_body('{"token":"a b"}'))
    names.append("not JSON")
    responses.append(_body("nope"))
    names.append("one byte too much")
    responses.append(_body(_padded_token(Int(MAX_TOKEN_BYTES) + 1)))
    for i in range(len(names)):
        var net = _Net()
        net.route(BLOB, _answers(_challenge(BEARER)))
        net.route(TOKEN_URL, _answers(responses[i]))
        var result = _run(net^, _request(BLOB, None, 3, True))
        assert_true(_is(result, NetError.status(401)), names[i])
        assert_equal(len(result.seen), 2, names[i])

    var exact = _Net()
    exact.route(BLOB, _answers2(_challenge(BEARER), _body("blob")))
    exact.route(TOKEN_URL, _answers(_body(_padded_token(Int(MAX_TOKEN_BYTES)))))
    var fits = _run(exact^, _request(BLOB, None, 3, True))
    assert_equal(fits.body, "blob")
    assert_equal(fits.seen[2], _pair(BLOB, _some("Bearer t")))

    var down = _Net()
    down.route(BLOB, _answers(_challenge(BEARER)))
    down.route(TOKEN_URL, _answers(_answer(0)))
    assert_true(_is(_run(down^, _request(BLOB, None, 3, True)), NetError.connect()))


# Proves no request is made after the deadline: a deadline that passes during a redirect ends the fetch with the deadline error
# before the next request is sent, and so does a token request. Catches a request made after its deadline.
def test_the_deadline_is_checked_before_every_request() raises:
    var clock = FakeClock()
    var redirecting = _Net()
    redirecting.late = Optional[FakeClock](clock.copy())
    redirecting.route(BLOB, _answers(_redirect(302, STORAGE)))
    var moved = _run_on(redirecting^, clock, _request(BLOB, None, 3, False))
    assert_true(_is(moved, NetError.deadline_exceeded()))
    assert_equal(len(moved.seen), 1)

    var other = FakeClock()
    var challenging = _Net()
    challenging.late = Optional[FakeClock](other.copy())
    challenging.route(BLOB, _answers(_challenge(BEARER)))
    var asked = _run_on(challenging^, other, _request(BLOB, None, 3, True))
    assert_true(_is(asked, NetError.deadline_exceeded()))
    assert_equal(len(asked.seen), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
