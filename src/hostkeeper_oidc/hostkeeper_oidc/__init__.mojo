"""`hostkeeper_oidc`: the check of a GitHub Actions OIDC token against an allow-list, in Mojo
(docs/design/mojo-hostkeeper.md, step H7). The port of the Rust crate `hostkeeper-oidc`.

The caller is the coordinator, which verifies the token of a CI job. The package reads no file and holds no clock: the
allow-list is read from its text, the time comes from the caller's `Clock`, the issuer's keys from its `KeySource`
and the spent token ids from its `SpentJtis`. The implementation lands in the step's next commit; the tests of
`tests/` are written first and name what it must offer.
"""
