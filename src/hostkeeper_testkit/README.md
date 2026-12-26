# hostkeeper_testkit

The fixtures the tests of `hostkeeper_release` build their inputs from: valid release manifests and entries for every
installer (`release_manifests`), and hand-built OpenPGP packets with their fingerprints, the real keyring and valid
repository entries (`release_registry`). The port of the support modules of `crates/hostkeeper-release/tests`.

Test-only: `hostkeeper_release` names it in `test_deps`, so only its welded tests reach it; no program links it. It
depends on `hostkeeper_config`, `hostkeeper_proto` and komira's `crypto`, never on `hostkeeper_release`, so a
fingerprint is computed here from the packets' bytes and not by the code under test. Its one welded test,
`tests/test_fixtures.mojo`, holds the fixtures themselves to the values the Rust support modules give.

`oidc_issuer` is the fixtures of `hostkeeper_oidc`'s tests (visible to `//src/hostkeeper_oidc:`, which names this package in
its `test_deps`): the three RSA keys of `crates/hostkeeper-oidc/testdata` as base64 constants, their modulus and exponent
read from the PKCS#8 DER with komira's ASN.1 helpers, the JWK and JWKS that publish them (`jwk`, `jwks_of`), the claims
of a token CI would send (`good_claims`), and `mint`, `mint_with` and `mint_raw`, which sign a token RS256 with komira's
`crypto.rsa_sha256_sign`. `tests/test_oidc_issuer.mojo` holds them to the values of the Rust crate's keys.
