# Pki directory fixtures

Two pki directories laid out as `PkiDir` (`src/store.rs`) writes them, which the Mojo package `src/hostkeeper_enroll` reads in
its tests (`tests/test_store_interop.mojo`, its `test_data`) and which this crate's `tests/enroll/store.rs` holds to the Rust
store: a store written by one implementation is read by the other, and a store a crash left behind is recovered by both the
same way (docs/design/mojo-hostkeeper.md, section 5, the row of the enrollment store: a store written by one side is read by
the other).

| directory | what |
|---|---|
| `enrolled/` | a host enrolled once: `SCHEMA`, `gen-1/{cert.pem, ca.pem, key, COMPLETE}`, `current.txt`, `facts.txt` |
| `leftovers/` | `enrolled/` plus what a crash leaves: `gen-2/cert.pem` (no `COMPLETE`), `current.tmp` (a half-made link), `pending/key.tmp` (a half-written key) and `pending/key` (the key of another, open request) |

What git cannot hold is not in the tree, and the tests make it:

* `current.txt` is the text `gen-1` (no newline), the target of the `current` link; the tests create the link.
* File modes are not relied on: the tests set the directories to 0700, the keys to 0600 and the other files to 0644, as the store
  writes them.
* `pending/` is not in `enrolled/`: a store that finished its enrollment has an empty one, which the store makes when it needs it.
* `facts.txt` states what the files hold, for the tests to compare with what they read: `host_id`, `not_before`, `not_after`
  (the seven days of the certificate), `ca_sha256` (the pin of the CA certificate in `ca.pem`) and `request_id` (the SHA-256 of
  the key's SubjectPublicKeyInfo, the request id of a request for that key). `leftovers/facts.txt` adds `pending_request_id`,
  the same for `pending/key`.

## How they were made

No Rust or OpenSSL was run to make them; they are assembled from files this repository already holds.

* `gen-1/cert.pem` is `host-web-1.cert` of `crates/hostkeeper-enrollment/tests/fixtures/ca`, the host certificate that crate's
  CA issued for `web-1` at 1800000000 (see its README), as PEM (base64 in lines of 64, `CERTIFICATE` label); `gen-1/ca.pem` is
  that directory's `ca.cert` the same way.
* `gen-1/key` and `pending/key` are PKCS#8 DER P-256 keys in the encoding RustCrypto writes (138 bytes, the public key
  included), made for these fixtures alone from the scalars `0x01` repeated 32 times and `0x02` repeated 32 times. They are
  test keys that guard nothing. They are not the key `host-web-1.cert` was issued for (that key was made at random by the
  CA crate's test and was not kept), so the certificate and key of a generation do not belong together: the fixture holds the
  layout and the bytes the stores read, not a certificate the enroller would accept. The encoder was checked by writing the
  scalar of `ca/ca.key` and getting that file back byte for byte.

## What holds them

* Rust: `tests/enroll/store.rs`, `a_committed_store_is_read_and_recovered_by_the_rust_store` (the files are read and recovered by
  `PkiDir`) and `the_committed_store_has_the_layout_the_rust_enroller_writes` (the names, the `SCHEMA` bytes and the empty
  `COMPLETE` are what the Rust enroller writes). A layout change that makes one of them fail is not
  additive (B8): the fixture stays as it is, and the change is reconsidered.
* Mojo: `src/hostkeeper_enroll/tests/test_store_interop.mojo`.
