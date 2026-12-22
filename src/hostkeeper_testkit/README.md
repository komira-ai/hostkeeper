# hostkeeper_testkit

The fixtures the tests of `hostkeeper_release` build their inputs from: valid release manifests and entries for every
installer (`release_manifests`), and hand-built OpenPGP packets with their fingerprints, the real keyring and valid
repository entries (`release_registry`). The port of the support modules of `crates/hostkeeper-release/tests`.

Test-only: `hostkeeper_release` names it in `test_deps`, so only its welded tests reach it; no program links it. It
depends on `hostkeeper_config`, `hostkeeper_proto` and komira's `crypto`, never on `hostkeeper_release`, so a
fingerprint is computed here from the packets' bytes and not by the code under test. Its one welded test,
`tests/test_fixtures.mojo`, holds the fixtures themselves to the values the Rust support modules give.
