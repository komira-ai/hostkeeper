# hostkeeper_oidc

The check of a GitHub Actions OIDC token against an allow-list, in Mojo: the port of the Rust crate
`crates/hostkeeper-oidc`, as step H7 of [the design page](../../docs/design/mojo-hostkeeper.md). The caller is the
coordinator, which verifies the token of a CI job; nothing else uses it. The package reads no file and holds no clock:
the allow-list is read from its text, the time comes from the caller's `Clock`, the issuer's keys from its `KeySource`
and the spent token ids from its `SpentJtis`. Reading the allow-list file itself waits for komira's trusted open (step
K57).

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
  issuer's own origin, over HTTPS only, behind a seam (`DocumentGetter`, one GET of a URL).
- `verifier`: `Verifier`, `Refusal` (with `name()`), `Verified`, `SpentJtis` and `RunJudge`.
- `jwt` is internal: the compact JWS taken apart and its RS256 signature checked.
- `testing`: a scripted `KeySource` (`FakeKeys`), `SpentInMemory` and `SettableClock`, for the tests of a caller.

The verifier is synchronous: its methods take `mut self`, and whoever shares one across threads serializes the calls
(step H11). So the Rust tests of a held key not being kept waiting by a slow fetch have no counterpart here.

Every refusal is a `Refusal` with a `kind` (a `comptime` constant per Rust variant), a `name()` (what the caller is told)
and a text word for word the Rust `#[error]` text; a claim's value is never repeated back. It is raised with a typed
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
var entry = list.entries()[0]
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
