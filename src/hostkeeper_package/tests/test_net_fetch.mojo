# =============================================================================
# test_net_fetch.mojo -- the fetch of an entry through the real `NetFetcher` over an in-memory network: a store's credential and
# its origin, the redirects of a store, and the token challenge of a registry, each as the fetch of a package sees them.
# =============================================================================
#
# The port of crates/hostkeeper-package/tests/fetch/network.rs (the rows that are the fetcher's own: the other rows of
# tests/fetch.rs are test_fetch.mojo's, over the scripted `FakeFetcher`), with the same names. The host is `Host` of `fakes` (a
# scratch directory with the stores `lan`, an oci store with the basic credential `Basic dXNlcjpzZWNyZXQ=`, and `b`, an https
# store that follows one redirect, as test_fakes.mojo describes it), the entries are `fakes.entry_of`, and the network is the
# table of answers per URL of test_net_request.mojo (each answer once, in order, and a 404 after), with the URL and the
# `Authorization` of every request recorded.
#
# A refusal is a `PackageFailure` (`deferred("fetch_failed")`: the source is down), compared by `==`.
# =============================================================================

from runtime_paths import test_tmpdir
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_package.failure import PackageFailure
from hostkeeper_package.fakes import ARCHIVE, ARTIFACT_AT, Host, bytes_of, entry_of, locations, sha256_hex
from hostkeeper_package.net import BodyReader, NetFetcher, ReadError, Response, Timeouts, Transport
from hostkeeper_package.ports import NetError
from hostkeeper_proto.release import Target

comptime BASIC = "Basic dXNlcjpzZWNyZXQ="


struct _Answer(Copyable, Movable):
    """What the network answers to one request."""

    var status: UInt16
    var location: Optional[String]
    var www_authenticate: Optional[String]
    var body: List[UInt8]

    def __init__(out self, status: UInt16):
        self.status = status
        self.location = None
        self.www_authenticate = None
        self.body = List[UInt8]()


def _ok(body: List[UInt8]) -> _Answer:
    var out = _Answer(200)
    out.body = body.copy()
    return out^


def _moved(to: String) -> _Answer:
    var out = _Answer(307)
    out.location = Optional[String](to.copy())
    return out^


def _challenge(header: String) -> _Answer:
    var out = _Answer(401)
    out.www_authenticate = Optional[String](header.copy())
    return out^


struct _Net(Movable):
    """An answer per URL in order (404 after), and every request with its `Authorization`, as text."""

    var urls: List[String]
    var queues: List[List[_Answer]]
    var asked: List[String]

    def __init__(out self):
        self.urls = List[String]()
        self.queues = List[List[_Answer]]()
        self.asked = List[String]()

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
        return _Answer(404)


struct _Reader(BodyReader, Movable):
    var data: List[UInt8]
    var at: Int

    def __init__(out self, var data: List[UInt8]):
        self.data = data^
        self.at = 0

    def read(mut self, max: Int) raises ReadError -> List[UInt8]:
        var out = List[UInt8]()
        while len(out) < max and self.at < len(self.data):
            out.append(self.data[self.at])
            self.at += 1
        return out^


struct _Shared(Transport, Copyable, Movable):
    """The network, shared with the test that reads its log."""

    comptime Body = _Reader

    var net: ArcPointer[_Net]

    def __init__(out self, net: ArcPointer[_Net]):
        self.net = net.copy()

    def open(self, url: String, timeouts: Timeouts) raises NetError -> Response[_Reader]:
        return self.open_with(url, Optional[String](), timeouts)

    def open_with(
        self, url: String, authorization: Optional[String], timeouts: Timeouts
    ) raises NetError -> Response[_Reader]:
        self.net[].asked.append(_pair(url, authorization))
        var next = self.net[].next(url)
        return Response(next.status, None, next.location.copy(), next.www_authenticate.copy(), _Reader(next.body.copy()))


def _pair(url: String, authorization: Optional[String]) -> String:
    if authorization:
        return url + " " + authorization.value()
    return url + " none"


def _some(text: String) -> Optional[String]:
    return Optional[String](text.copy())


struct _Seen(Movable):
    """A result and the requests that led to it."""

    var failure: Optional[PackageFailure]
    var asked: List[String]

    def __init__(out self):
        self.failure = None
        self.asked = List[String]()


def _through(host: Host, var net: _Net, target: Target) raises -> _Seen:
    """Runs the entry through `NetFetcher` over `net`; the refusal if any, and the requests."""
    var shared = ArcPointer[_Net](net^)
    var fetcher = NetFetcher(_Shared(shared), host.clock.copy())
    var seen = _Seen()
    try:
        _ = host.run(fetcher.copy(), target)
    except e:
        seen.failure = Optional[PackageFailure](e.copy())
    seen.asked = shared[].asked.copy()
    return seen^


def _archive() -> List[UInt8]:
    return bytes_of(ARCHIVE)


def _lan(repository: String) -> String:
    """The `lan` store's URL for the repository `repository` and the blob whose bytes are the archive."""
    return "https://lan.example/v2/" + repository + "/blobs/sha256:" + sha256_hex(_archive())


def _at_lan() raises -> Target:
    """An entry with its artifact at the `lan` store (an oci store with a basic credential)."""
    var stores = List[String]()
    stores.append("lan")
    var places = List[String]()
    places.append("team/app")
    return entry_of(_archive(), locations(stores, places))


def _one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def _answers(a: _Answer) -> List[_Answer]:
    var out = List[_Answer]()
    out.append(a.copy())
    return out^


def _answers2(a: _Answer, b: _Answer) -> List[_Answer]:
    var out = _answers(a)
    out.append(b.copy())
    return out^


def _is_down(seen: _Seen) -> Bool:
    return Bool(seen.failure) and seen.failure.value() == PackageFailure.deferred("fetch_failed")


def _hop(n: Int) -> String:
    return "https://storage.example/hop/" + String(n)


def _chain(artifact: String, hops: Int) -> _Net:
    """A network where `artifact` redirects to `hop(1)`, each hop to the next, and the last of `hops` hops gives the archive."""
    var net = _Net()
    net.route(artifact, _answers(_moved(_hop(1))))
    for n in range(1, hops + 1):
        if n == hops:
            net.route(_hop(n), _answers(_ok(_archive())))
        else:
            net.route(_hop(n), _answers(_moved(_hop(n + 1))))
    return net^


# Proves the credential file's value reaches the store's base origin as `Authorization`, and a redirect inside that origin keeps
# it while one to another origin (the registry's blob storage) drops it. Catches a credential not sent, sent to the storage host,
# or lost on a same-origin hop.
def test_the_credential_goes_to_the_base_origin_and_not_past_a_cross_origin_redirect() raises:
    var host = Host.new(test_tmpdir(), "net_credential", False)
    var artifact = _lan("team/app")
    var inside = "https://lan.example/inside/blob"
    var storage = "https://storage.example/blob/1"
    var net = _Net()
    net.route(artifact, _answers(_moved(inside)))
    net.route(inside, _answers(_moved(storage)))
    net.route(storage, _answers(_ok(_archive())))
    var seen = _through(host, net^, _at_lan())
    assert_false(Bool(seen.failure))
    assert_equal(len(seen.asked), 3)
    assert_equal(seen.asked[0], _pair(artifact, _some(BASIC)))
    assert_equal(seen.asked[1], _pair(inside, _some(BASIC)))
    assert_equal(seen.asked[2], _pair(storage, Optional[String]()))


# Proves a redirect to `http://` is no connection (the source is down), a redirect past the store's count is its status (the
# source is down too), and the count itself is followed: an `oci` store follows 3 and the `https` store `b` follows 1. Catches a
# redirect off HTTPS followed, and a count that is off by one in either direction.
def test_redirects_are_https_only_and_bounded_by_the_stores_count() raises:
    var host = Host.new(test_tmpdir(), "net_redirects", False)
    var artifact = _lan("team/app")

    var plain = _Net()
    plain.route(artifact, _answers(_moved("http://storage.example/blob")))
    var refused = _through(host, plain^, _at_lan())
    assert_true(_is_down(refused))
    assert_equal(len(refused.asked), 1)

    var three = _through(host, _chain(artifact, 3), _at_lan())
    assert_false(Bool(three.failure))
    var four = _through(host, _chain(artifact, 4), _at_lan())
    assert_true(_is_down(four))
    assert_equal(len(four.asked), 4)

    var stores = List[String]()
    stores.append("b")
    var places = List[String]()
    places.append(String(ARTIFACT_AT))
    var on_b = entry_of(_archive(), locations(stores, places))
    var b_url = "https://b.example/" + String(ARTIFACT_AT)
    var one = _Net()
    one.route(b_url, _answers(_moved(_hop(1))))
    one.route(_hop(1), _answers(_ok(_archive())))
    assert_false(Bool(_through(host, one^, on_b).failure))
    var two = _Net()
    two.route(b_url, _answers(_moved(_hop(1))))
    two.route(_hop(1), _answers(_moved(_hop(2))))
    two.route(_hop(2), _answers(_ok(_archive())))
    var past = _through(host, two^, on_b)
    assert_true(_is_down(past))
    assert_equal(len(past.asked), 2)


# Proves an OCI `401` with a `Bearer` challenge whose realm is on the store's origin is answered with one token request carrying
# the basic credential, and the blob is asked again with the token; a realm on another origin is not answered: the source is
# down and no token is asked for. Catches a token fetched from a host the store did not trust, and a challenge that is not
# answered at all.
def test_a_token_challenge_is_answered_on_the_stores_origin_only() raises:
    var host = Host.new(test_tmpdir(), "net_challenge", False)
    var artifact = _lan("team/app")
    var own = 'Bearer realm="https://lan.example/token",service="lan",scope="repository:team/app:pull"'
    var token_url = "https://lan.example/token?service=lan&scope=repository%3Ateam%2Fapp%3Apull"
    var net = _Net()
    net.route(artifact, _answers2(_challenge(own), _ok(_archive())))
    net.route(token_url, _answers(_ok(bytes_of('{"token":"tok"}'))))
    var seen = _through(host, net^, _at_lan())
    assert_false(Bool(seen.failure))
    assert_true(len(seen.asked) >= 3)
    assert_equal(seen.asked[0], _pair(artifact, _some(BASIC)))
    assert_equal(seen.asked[1], _pair(token_url, _some(BASIC)))
    assert_equal(seen.asked[2], _pair(artifact, _some("Bearer tok")))

    var foreign = 'Bearer realm="https://auth.example/token",service="lan",scope="x"'
    var elsewhere = _Net()
    elsewhere.route(artifact, _answers(_challenge(foreign)))
    var refused = _through(host, elsewhere^, _at_lan())
    assert_true(_is_down(refused))
    assert_equal(len(refused.asked), 1)
    assert_equal(refused.asked[0], _pair(artifact, _some(BASIC)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
