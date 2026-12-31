"""`hostkeeper_oidc`: the check of a GitHub Actions OIDC token against an allow-list, in Mojo
(docs/design/mojo-hostkeeper.md, step H7). The port of the Rust crate `hostkeeper-oidc`.

The caller is the coordinator, which verifies the token of a CI job. The package reads no file and holds no clock: the
allow-list is read from its text, the time comes from the caller's `Clock`, the issuer's keys from its `KeySource` and
the spent token ids from its `SpentJtis`.

Modules:
  - config       : `AllowList`, `OidcConfig` and `ConfigError`, read from a TOML text.
  - refusal      : `Refusal`, why a token is refused.
  - jwt          : the compact JWS taken apart and its RS256 signature checked (internal).
  - keys         : `KeySource`, `KeyCache`, the JWKS read.
  - fetch_error  : `FetchError`, `FetchCause` and `DiscoveryError`, why the issuer's keys could not be fetched.
  - https        : `HttpsKeys`, the discovery of the issuer's keys behind a `DocumentGetter`.
  - tls_getter   : `TlsDocumentGetter`, the production `DocumentGetter`: one HTTPS GET over komira's `http_client`.
  - spent        : `Clock`, `SpentJtis`, `RunJudge` and `Verified`.
  - verifier     : `Verifier`.
  - testing      : `FakeKeys`, `SpentInMemory` and `SettableClock`, for the tests of a caller.
"""

from hostkeeper_oidc.config import (
    AllowList,
    ConfigError,
    DEFAULT_MAX_LIFETIME_SECS,
    LEEWAY_SECS,
    MAX_LIFETIME_CEILING_SECS,
    OidcConfig,
)
from hostkeeper_oidc.fetch_error import DiscoveryError, FetchCause, FetchError
from hostkeeper_oidc.https import (
    DocumentGetter,
    HttpsKeys,
    KeySourceError,
    MAX_DOCUMENT_BYTES,
    Roots,
)
from hostkeeper_oidc.keys import KeyCache, KeySource, MAX_KEY_AGE_SECS
from hostkeeper_oidc.refusal import Refusal
from hostkeeper_oidc.spent import Clock, RunJudge, SpentEntry, SpentError, SpentJtis, Verified
from hostkeeper_oidc.tls_getter import TlsDocumentGetter
from hostkeeper_oidc.verifier import MAX_REMEMBERED_JTIS, Verifier
