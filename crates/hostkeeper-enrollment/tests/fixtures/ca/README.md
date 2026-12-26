# CA fixtures written by this crate

A CA made by `Ca::init`, and certificates it issued, as this crate writes them. The Mojo package
`src/hostkeeper_enrollment` reads them in its tests (its `test_data`): a CA written by Rust loads there, and the
certificates the Mojo CA issues have the profile of these. `tests/reads.rs` holds them to this crate: the CA
opens with `Ca::open`, and each certificate is what `Ca::issue_host` and `Ca::issue_server` write for its inputs.

All were made at `NOW` = 1800000000 (the fixed clock of `tests/support`).

| file | what |
|---|---|
| `ca.key` | the CA key, PKCS#8 DER, as `Ca::init` writes it |
| `ca.cert` | the CA certificate, DER, as `Ca::init` writes it |
| `host-web-1.cert` | `issue_host` for host id `web-1`, the key of `../v1/p256-csr.der`, 604800 seconds, serial 7 |
| `server.cert` | `issue_server` for `coordinator.example` and `hostkeeper.example`, the same key, 7776000 seconds, serial 8 |
| `csr-pending.der` | a request for `host:pending` by one P-256 key, as `tests/support` makes them |
| `csr-someone-else.der` | the same key, `host:someone-else` |
| `csr-no-prefix.der` | the same key, `web-1` (no `host:`) |
| `csr-bad-id.der` | the same key, `host:Web_1` |
| `csr-empty-id.der` | the same key, `host:` |
| `csr-two-names.der` | the same key, `host:pending` and an organisation `fleet` |
| `csr-organisation.der` | the same key, only an organisation `host:web-1` |
| `csr-asking.der` | the same key, `host:pending`, asking for a DNS name `evil.example`, `serverAuth`, `CA:TRUE` and `keyCertSign` |
| `csr-p384.der` | a P-384 key, `host:pending` |
| `csr-ed25519.der` | an Ed25519 key, `host:pending` |
