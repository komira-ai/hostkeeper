# hostkeeper_oidc

The check of a GitHub Actions OIDC token against an allow-list, in Mojo: the port of the Rust crate
`crates/hostkeeper-oidc`, as step H7 of [the design page](../../docs/design/mojo-hostkeeper.md). The caller is the
coordinator, which verifies the token of a CI job; nothing else uses it. The package reads no allow-list file and
holds no clock: the allow-list is read from its text, the time comes from the caller's `Clock`, the issuer's keys from
its `KeySource` and the spent token ids from its `SpentJtis`. Reading the allow-list file itself waits for komira's
trusted open (step K57).

One rule set, in this order (RFC 8725): the token's shape and header (`alg` is RS256 by fiat, no key-locating header),
the key by `kid` and the signature, `iss`, `aud`, the times (`exp`, `nbf`, `iat` with a 60 s leeway, and a limit on
`exp - iat`), `repository_id`, `job_workflow_ref`, `ref` and `environment`, `event_name`, `runner_environment`, and last
the `jti`, which is remembered until the token's `exp` so a second use is refused. Nothing in a token is read before its
signature holds. The signature is checked with komira's `crypto` (aws-lc); no cryptographic code is written here.

What it holds, by module:

- `config`: `AllowList` and `OidcConfig`, read from the `[remote_operator]` table (or several `[[remote_operator]]`
  tables) of a TOML text with komira's `toml`, refusing every key it does not know, and `ConfigError`.
- `keys`: `KeySource`, the issuer's JWKS; `KeyCache`, which fetches for an unknown `kid` at most once per refetch
  interval and again when the key set is older than `MAX_KEY_AGE_SECS`, keeps the keys it holds when a fetch fails and
  fails closed when the first one does.
- `https`: `HttpsKeys`, the production `KeySource`: the issuer's discovery document, then the `jwks_uri` it names, on the
  issuer's own origin, over HTTPS only, behind a seam (`DocumentGetter`, one GET of a URL), with `Roots` and
  `KeySourceError`.
- `tls_getter`: `TlsDocumentGetter`, the production `DocumentGetter`, over komira's `http_client`: one connection per
  GET, `ClientTlsConnector` trusting komira's bundled roots (`Roots.system()`) or the certificates of one PEM file
  (`Roots.given(path)`), never the host's trust store; no redirect is followed, `Connection: close` and
  `User-Agent: hostkeeper-oidc` are sent, a body over `MAX_DOCUMENT_BYTES` is `length limit exceeded`, a status that is
  not a success is `status <code> <reason>`, and a request not answered within the timeout is `FetchCause.TIMED_OUT`.
  `TlsDocumentGetter.open(roots, timeout_secs)` raises `KeySourceError` when the roots hold no certificate.
- `fetch_error`: `FetchError` (what `KeySource.jwks` raises: failed, timed out, discovery refused, not UTF-8),
  `FetchCause` and `DiscoveryError`, each with the Rust `#[error]` text.
- `verifier`: `Verifier`, `Refusal` (with `name()`), `Verified`, `SpentJtis` and `RunJudge`.
- `jwt` is internal: the compact JWS taken apart and its RS256 signature checked.
- `testing`: a scripted `KeySource` (`FakeKeys`), `SpentInMemory` and `SettableClock`, for the tests of a caller.

Not ported, and why:

- Reading the allow-list from a file (`AllowList::from_file`, `ConfigError::Read`): komira's trusted open does not exist yet (step K57); the
  caller reads the file and gives its text to `AllowList.parse`.
- The system clock (`system_clock`): the caller supplies `Clock`; the package holds no wall clock.
- The concurrency of the Rust verifier (`async`, a shared `Arc`): the Mojo verifier is synchronous (its methods take
  `mut self`, and whoever shares one across threads serializes the calls, step H11), so the Rust tests of
  concurrent fetches (a held key not kept waiting by a slow fetch, one fetch for many waiting tokens) have no counterpart.
- The `tracing` warning when a refetch fails and the error log when a spent id cannot be recorded: the package logs
  nothing; the cache keeps its keys and the refusal says why.
- The `Debug` text of the Rust types, and `rustls` roots from the host (`Roots::System` is komira's bundle here).
- A timeout that bounds the whole fetch: komira's client bounds the request from its sending to the response head, not
  the connection and handshake before it.

A deliberate difference: a JSON object with a repeated key in a token's header or payload is refused as malformed
(`refuse_duplicate_keys`), where serde keeps the last value. It is stricter, never looser, and no signed token of the
issuer has one.

Every refusal is a `Refusal` with a `kind` (a `comptime` constant per Rust variant), a `name()` (what the caller is told)
and a text word for word the Rust `#[error]` text; a claim's value is never repeated back. The texts of `FetchError`,
`DiscoveryError`, `KeySourceError` and `SpentError` are the Rust texts too; the detail a JSON or TOML parse error carries
(in `ConfigError.PARSE`, `JwksError.NOT_JSON`, `DiscoveryError.NOT_JSON`) is komira's `json` or `toml` text, not serde's. It is raised with a typed
`raises`, so a caller names what it catches. The public functions take and return owned values only; no pointers.

## Examples

An allow-list read from its text, with the defaults of what it leaves out:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_oidc import AllowList

var list = AllowList.parse(
    '''[remote_operator]
issuer = "https://token.actions.githubusercontent.com"
audience = "hostkeeper"
repository_id = "4242"
job_workflow_ref = ["example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"]
refs = ["refs/heads/main"]
'''
)
var entry = list.entries()[0].copy()
assert_equal(entry.repository_id, "4242")
assert_equal(entry.runner_environment, "github-hosted")
assert_equal(entry.max_lifetime_secs, UInt64(600))
assert_equal(entry.event_names[0], "push")
assert_equal(entry.event_names[1], "workflow_dispatch")
```

An allow-list that would let a pull request deploy is refused, with the Rust crate's text:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_oidc import ConfigError, OidcConfig

var text = String()
try:
    _ = OidcConfig.parse(
        '''[remote_operator]
issuer = "https://i.example"
audience = "a"
repository_id = "1"
job_workflow_ref = ["o/r/.github/workflows/w.yml@refs/heads/main"]
refs = ["refs/heads/main"]
event_names = ["pull_request"]
'''
    )
except e:
    text = String(e)
assert_equal(text, "remote_operator: event_names must be non-empty and never a pull_request event")
```

The limits of an entry, the optional lists it carries for the caller (the services a token may set and the host groups it
may deploy to), and the one-entry allow-list made from it:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_oidc import AllowList, DEFAULT_MAX_LIFETIME_SECS, LEEWAY_SECS, MAX_LIFETIME_CEILING_SECS, OidcConfig

assert_equal(DEFAULT_MAX_LIFETIME_SECS, UInt64(600))
assert_equal(MAX_LIFETIME_CEILING_SECS, UInt64(3600))
assert_equal(LEEWAY_SECS, UInt64(60))

var entry = OidcConfig.parse(
    '''[remote_operator]
issuer = "https://token.example"
audience = "hostkeeper"
repository_id = "4242"
repository = "example-org/example-repo"
job_workflow_ref = ["example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"]
refs = ["refs/heads/main"]
environments = ["canary"]
services = ["web", "api"]
host_groups = ["canary"]
max_token_lifetime_secs = 300
'''
)
assert_equal(entry.repository.value(), "example-org/example-repo")
assert_equal(entry.environments[0], "canary")
assert_equal(entry.max_lifetime_secs, UInt64(300))
assert_equal(entry.services.value()[1], "api")
assert_equal(entry.host_groups.value()[0], "canary")

var list = AllowList.of(entry.copy())
assert_equal(list.issuer(), "https://token.example")
assert_equal(len(list.entries()), 1)
assert_true(list.entries()[0] == entry)

var text = String()
try:
    _ = OidcConfig.parse(
        '''[remote_operator]
issuer = "https://token.example"
audience = "hostkeeper"
repository_id = "4242"
job_workflow_ref = ["o/r/.github/workflows/w.yml@refs/heads/main"]
refs = ["refs/heads/main"]
unknown_key = 1
'''
    )
except e:
    text = String(e)
assert_equal(text, "remote_operator: unknown field `unknown_key`")
```

A token that is not a compact JWS is refused before any key is fetched, and the answer names why:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_oidc import AllowList, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory

var verifier = Verifier(
    AllowList.parse(
        '''[remote_operator]
issuer = "https://i.example"
audience = "a"
repository_id = "1"
job_workflow_ref = ["o/r/.github/workflows/w.yml@refs/heads/main"]
refs = ["refs/heads/main"]
'''
    ),
    FakeKeys.always('{"keys":[]}'),
    30,
    SettableClock(1800000000),
    SpentInMemory(),
)
var name = String()
var text = String()
try:
    _ = verifier.verify("a.b")
except e:
    name = e.name()
    text = String(e)
assert_equal(name, "malformed")
assert_equal(text, "malformed token: a token has three dot-separated parts")
assert_equal(verifier.cache.source.fetches, 0)
```

A token signed by the issuer is verified against the allow-list, and a run the file does not name is judged by the
caller: `Verifier.verify_open` leaves the repository, workflow, ref and environment rules to a `RunJudge`, which is asked
before the token's `jti` is spent and refuses with a `Refusal`. The key here is the throwaway one of this package's tests
(2048-bit RSA, published, used by no deployment); the token is made with komira's `crypto`:

```mojo module
from std.testing import assert_equal, assert_true

from crypto import rsa_sha256_sign
from encoding import base64_decode, base64_url_encode_nopad

from hostkeeper_oidc import AllowList, Refusal, RunJudge, Verified, Verifier
from hostkeeper_oidc.testing import FakeKeys, SettableClock, SpentInMemory

comptime NOW: UInt64 = 1800000000
comptime ISSUER = "https://token.example"
comptime WORKFLOW = "example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"

comptime KEY_PKCS8 = (
    "MIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYwggSiAgEAAoIBAQDK3R5BXVJAAYg0NRt6ZXj6V16EPdc3Fr+FAp14nROaaf2f"
    "4N3Zm82RGyzx8qC0451liwAnPk+uO5OnuF0JrdMm7mJB0t8WXFCcKZZVQSWcepy8mbskB2hiED1WUYcFy56f4O5qmOys/lZn"
    "X9HsY7DHkdpFbp7Osd3YBPr8VrUlvLVS42maE+aqA8aeoQ4sWZQkf8ElUfNWg/30sbMc7z7g+bzfuLEwggdaOnBGYYZYS/j8"
    "rnIgbgLPYAljN+NP4oirXzmdNq8fnGFPTvH2w3+wGPBkZIfVfEikPet7ypgobkadJwAPQD+BqYvDVfs8Xc0HLf7BRJhbqwbe"
    "ZIhst9GjAgMBAAECggEANfvhsUNEQAQoWrxHM6sNJpFZdZd/TgmfraWkghRKwyyxcXpFj0MG0TaKH1iRq5FmsT7sK4VJbvQr"
    "ttY46/p11kZZn2qeMzUdvnDSsJ1FhP6b9xRx2ISgInhv2iiX5dLpw2H4ECXh1adZFulI078zq+gETbXCTP7IKlQo9j2ctw2n"
    "SfjBFLj+8h913cK0vogP+7OBuQAX6mLPDb1SExSipKusUYvhRfuk9mMyuSEKActu3FPodyc5OEcRjYZCa+2BXm7ZU7WJT6sC"
    "IFlOzZvojKA4/povTYkir6e3EdPMUFpa5yl/mkaM11EQDuJkoVSLrvFz6b6QAUVFc1ph6h1UAQKBgQDuWNlsof395lL84FBm"
    "tknRNn3MSTPDBWsDKceEKLxSJG1Ed3cckGalBgSQFTaCbVOHeaNJpLrYP4y1B00s6sVJbw/nXL4/oirfe6GJ6lDbq0T9GuaO"
    "BFFgmRrzxa0WoLnsluSkIcKWMTyFnEBtX4aTYW235Qy9c4i8LN9SaQF70QKBgQDZ433ZEnokQZmnfoqg3ero7BPYBeWSzh8u"
    "sG21hi9RWxsEbRFkc4dCl7sk02cYEw1WJ2gX4WZcXCbL1ipcaRukhVlOdNyH1tzQGqw+nH7/fWsehN2YeIAogGpEXw6Ah5tK"
    "gFKzPbk2Q03p+E+DeVv3XXSb827nl3+rGGR84H53MwKBgC9zIr3ctgrw6n6LTZZVHfb3iS29OP/POVGk5KJr1anotJQX0G+w"
    "U67wtsHUZ0ip6SIkVhyYHdZlOGblsDiL+IC5Cop9zSYv66cYHr2tFzHUM+TLkTCerXC0qkfzh5TkpH70P0ppqipqXOkghTcA"
    "+HKox8X/ZHzm3kbQDBmE7BWxAoGAE7f1zK5SZXOWX0UhcJuExd2Pki4+b4G96rDGzPW+1IMFN+pS959I72rh4dxL6S7YNyLL"
    "1dVtORCR5kKUhNZyTPpQcbw7tQNp6l9vlR7+k0qbZiCqGUFWf9PXSia8Hj+nex+P3G7KkzGWHIV/VKun+gP4KKDoOYdJY4eK"
    "mI6Mg2cCgYARYAoGxO6wKnH/8YGkA462Mtsbt+Jtpbyw5KcqLXplLxsUWpYy8iQEqQOpq6jzDyX8zBZO9W1JlncoZjLNF3ER"
    "F0gmD2rAyzlkcQVa7AINHFk26CVtW4447trnQy3P+WyP8AaFHvOfTu5ITAQ6qjMXprGplGh6wDK/YVkZTpBiWg=="
)

comptime KEY_N = (
    "yt0eQV1SQAGINDUbemV4-ldehD3XNxa_hQKdeJ0Tmmn9n-Dd2ZvNkRss8fKgtOOdZYsAJz5PrjuTp7hdCa3TJu5iQdLfFlxQ"
    "nCmWVUElnHqcvJm7JAdoYhA9VlGHBcuen-DuapjsrP5WZ1_R7GOwx5HaRW6ezrHd2AT6_Fa1Jby1UuNpmhPmqgPGnqEOLFmU"
    "JH_BJVHzVoP99LGzHO8-4Pm837ixMIIHWjpwRmGGWEv4_K5yIG4Cz2AJYzfjT-KIq185nTavH5xhT07x9sN_sBjwZGSH1XxI"
    "pD3re8qYKG5GnScAD0A_gamLw1X7PF3NBy3-wUSYW6sG3mSIbLfRow"
)


struct RepositoryJudge(RunJudge):
    """Admits the runs of one repository and refuses the rest, as the coordinator's open mode does."""

    var repository: String
    var asked: Int

    def __init__(out self, repository: String):
        self.repository = repository
        self.asked = 0

    def admits(mut self, who: Verified) raises Refusal:
        self.asked += 1
        if not who.repository or who.repository.value() != self.repository:
            raise Refusal(Refusal.REPOSITORY)


def mint(jti: String, repository: String, repository_id: String) raises -> String:
    var header = String('{"alg":"RS256","typ":"JWT","kid":"k1"}')
    var claims = String('{"iss":"') + ISSUER + '","aud":"hostkeeper","sub":"repo:' + repository + '"'
    claims += ',"exp":1800000300,"iat":1800000000,"nbf":1800000000,"jti":"' + jti + '"'
    claims += ',"repository_id":"' + repository_id + '","repository":"' + repository + '"'
    claims += ',"job_workflow_ref":"' + WORKFLOW + '","workflow_ref":"' + WORKFLOW + '"'
    claims += ',"ref":"refs/heads/main","event_name":"push","runner_environment":"github-hosted"'
    claims += ',"sha":"0123456789abcdef0123456789abcdef01234567"}'
    var signing_input = base64_url_encode_nopad(header.as_bytes()) + "." + base64_url_encode_nopad(claims.as_bytes())
    var key = base64_decode(String(KEY_PKCS8))
    var signature = rsa_sha256_sign(Span(key), signing_input.as_bytes())
    return signing_input + "." + base64_url_encode_nopad(Span(signature))


def refusal_of_open(mut verifier: Verifier[FakeKeys, SpentInMemory, SettableClock], token: String, mut judge: RepositoryJudge) -> String:
    try:
        _ = verifier.verify_open(token, judge)
    except e:
        return e.name()
    return String("accepted")


def main() raises:
    var jwks = String('{"keys":[{"kty":"RSA","kid":"k1","use":"sig","alg":"RS256","e":"AQAB","n":"') + String(KEY_N) + '"}]}'
    var record = SpentInMemory()
    var verifier = Verifier(
        AllowList.parse(
            '''[remote_operator]
issuer = "https://token.example"
audience = "hostkeeper"
repository_id = "4242"
job_workflow_ref = ["example-org/example-repo/.github/workflows/deploy.yml@refs/heads/main"]
refs = ["refs/heads/main"]
'''
        ),
        FakeKeys.always(jwks),
        30,
        SettableClock(NOW),
        record.copy(),
    )

    # The open mode: the judge is asked once, with the run, and the token is spent.
    var judge = RepositoryJudge("example-org/example-repo")
    var who = verifier.verify_open(mint("jti-open", "example-org/example-repo", "4242"), judge)
    assert_equal(judge.asked, 1)
    assert_equal(who.jti, "jti-open")
    assert_equal(who.repository.value(), "example-org/example-repo")
    assert_equal(who.git_ref.value(), "refs/heads/main")
    assert_equal(who.workflow_ref.value(), WORKFLOW)
    assert_equal(who.job_workflow_ref, WORKFLOW)
    assert_equal(who.sha.value(), "0123456789abcdef0123456789abcdef01234567")
    assert_equal(who.entry, 0)
    # The caller decides who may set what: the open mode names no services and no host groups.
    assert_true(not who.services.copy())
    assert_true(not who.host_groups)
    assert_equal(verifier.remembered(), 1)
    assert_equal(record.entries()[0].jti, "jti-open")
    assert_equal(record.entries()[0].until, NOW + 360)

    # A run the judge refuses leaves no trace: its token is not spent.
    var stranger = mint("jti-stranger", "example-org/other", "999")
    assert_equal(refusal_of_open(verifier, stranger, judge), "repository")
    assert_equal(verifier.remembered(), 1)

    # The same token again is a replay, even for the open mode.
    var again = mint("jti-open", "example-org/example-repo", "4242")
    assert_equal(refusal_of_open(verifier, again, judge), "replayed")

    # The file mode (`verify`) matches the run against the allow-list itself.
    var name = String()
    try:
        _ = verifier.verify(stranger)
    except e:
        name = e.name()
    assert_equal(name, "repository")
    var admitted = verifier.verify(mint("jti-file", "example-org/example-repo", "4242"))
    assert_equal(admitted.repository_id, "4242")
    assert_equal(len(record.entries()), 2)
```

The issuer's keys come from its discovery document and the `jwks_uri` it names, through a `DocumentGetter` (a scripted one
here; `TlsDocumentGetter` is the production one), and a `KeyCache` holds them. A `jwks_uri` off the issuer's origin is
refused, and so is a cache that has no key to give:

```mojo module
from std.testing import assert_equal

from hostkeeper_oidc import DocumentGetter, FetchCause, FetchError, HttpsKeys, KeyCache, MAX_KEY_AGE_SECS
from hostkeeper_oidc.testing import FakeKeys


struct ScriptedGetter(DocumentGetter):
    """Answers the discovery document of `https://token.example` naming `jwks_uri`, and an empty key set there (or a 404)."""

    var jwks_uri: String
    var fail_jwks: Bool
    var asked: List[String]

    def __init__(out self, jwks_uri: String, fail_jwks: Bool = False):
        self.jwks_uri = jwks_uri
        self.fail_jwks = fail_jwks
        self.asked = List[String]()

    def get(mut self, url: String) raises FetchCause -> List[UInt8]:
        self.asked.append(url)
        var body = String()
        if url == "https://token.example/.well-known/openid-configuration":
            body = String('{"issuer":"https://token.example","jwks_uri":"') + self.jwks_uri + '"}'
        elif url == self.jwks_uri and not self.fail_jwks:
            body = String('{"keys":[]}')
        else:
            raise FetchCause(FetchCause.STATUS, "status 404 Not Found")
        var out = List[UInt8]()
        out.extend(body.as_bytes())
        return out^


def main() raises:
    var source = HttpsKeys("https://token.example", ScriptedGetter("https://token.example/jwks"))
    assert_equal(source.jwks(), '{"keys":[]}')
    assert_equal(len(source.getter.asked), 2)
    assert_equal(source.getter.asked[1], "https://token.example/jwks")

    var off = HttpsKeys("https://token.example", ScriptedGetter("https://elsewhere.example/jwks"))
    var text = String()
    var kind = -1
    try:
        _ = off.jwks()
    except e:
        text = String(e)
        kind = e.kind
    assert_equal(
        text,
        "https://token.example/.well-known/openid-configuration: jwks_uri is not on the issuer's origin",
    )
    assert_equal(kind, FetchError.DISCOVERY)
    assert_equal(len(off.getter.asked), 1)

    var missing = HttpsKeys("https://token.example", ScriptedGetter("https://token.example/other", True))
    var status = String()
    try:
        _ = missing.jwks()
    except e:
        status = String(e)
    assert_equal(status, "https://token.example/other: status 404 Not Found")

    # A key set with no signing key leaves the cache with nothing to give: the first fetch fails closed.
    var cache = KeyCache(FakeKeys.always('{"keys":[]}'), 30)
    assert_equal(MAX_KEY_AGE_SECS, UInt64(3600))
    var name = String()
    try:
        _ = cache.key("k1", 1800000000)
    except e:
        name = e.name()
    assert_equal(name, "keys_unavailable")
    assert_equal(cache.source.fetches, 1)
```

The caller's own clock and record of spent token ids (`Clock`, `SpentJtis`): the verifier reads the ids spent before once,
when it is made, and drops the ones already past; a record that already holds an id answers `SpentError.ALREADY_EXISTS`:

```mojo module
from std.testing import assert_equal, assert_true

from hostkeeper_oidc import AllowList, Clock, SpentEntry, SpentError, SpentJtis, Verifier
from hostkeeper_oidc.testing import FakeKeys


struct FixedClock(Clock):
    var unix_secs: UInt64

    def __init__(out self, now: UInt64):
        self.unix_secs = now

    def now_unix(self) -> UInt64:
        return self.unix_secs


struct HeldRecord(SpentJtis):
    """A record that holds ids spent before and refuses to record the same id twice."""

    var held: List[SpentEntry]

    def __init__(out self):
        self.held = List[SpentEntry]()
        self.held.append(SpentEntry("jti-past", 1799999000))
        self.held.append(SpentEntry("jti-live", 1800000500))

    def load(self) -> List[SpentEntry]:
        return self.held.copy()

    def record(mut self, jti: String, until: UInt64) raises SpentError:
        for i in range(len(self.held)):
            if self.held[i].jti == jti:
                raise SpentError(SpentError.ALREADY_EXISTS)
        self.held.append(SpentEntry(jti, until))


def main() raises:
    var verifier = Verifier(
        AllowList.parse(
            '''[remote_operator]
issuer = "https://token.example"
audience = "hostkeeper"
repository_id = "4242"
job_workflow_ref = ["o/r/.github/workflows/w.yml@refs/heads/main"]
refs = ["refs/heads/main"]
'''
        ),
        FakeKeys.always('{"keys":[]}'),
        30,
        FixedClock(1800000000),
        HeldRecord(),
    )
    # Only the id not yet past is remembered.
    assert_equal(verifier.remembered(), 1)

    var record = HeldRecord()
    var text = String()
    try:
        record.record("jti-live", 1800000900)
    except e:
        assert_true(e.kind == SpentError.ALREADY_EXISTS)
        text = String(e)
    assert_equal(text, "the token id is already recorded as spent")
    assert_equal(String(SpentError(SpentError.UNAVAILABLE)), "the spent token ids cannot be recorded")
```

The production getter is made from roots, and roots that hold no certificate are refused before anything is fetched:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_oidc import KeySourceError, Roots, TlsDocumentGetter

var text = String()
try:
    _ = TlsDocumentGetter.open(Roots.given("/no/such/roots.pem"), 20)
except e:
    text = String(e)
assert_equal(text, "no trusted root certificates for fetching the issuer's keys")
```

An issuer's keys, fetched over TLS through discovery (a server on loopback with a test certificate does this in
`tests/test_tls_getter.mojo`):

```mojo
from hostkeeper_oidc import HttpsKeys, Roots, TlsDocumentGetter

def keys_of(issuer: String) raises -> String:
    var getter = TlsDocumentGetter.open(Roots.system(), 10)
    var source = HttpsKeys(issuer, getter^)
    return source.jwks()
```
