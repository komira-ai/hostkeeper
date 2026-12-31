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

## The stand-in coordinator

The tests of `hostkeeper_link` and `hostkeeper_enroll` talk to a coordinator on loopback (`//src/hostkeeper_link:` and
`//src/hostkeeper_enroll:` see this package). Two servers run on I/O lane threads of a runtime from `lane()`, and the
client blocks on the test thread: `serve_json` (a mutual-TLS JSON heartbeat server, one connection per scripted reply)
and `serve_grpc` (komira's `HttpServer` over TLS with h2). `grpc_stand_in` answers from a `CoordinatorModel`, which has
no network and no thread, so its logic is held in process (`tests/test_coordinator_model.mojo`) and its wire framing with
komira's own client (`tests/test_grpc_stand_in.mojo`).

```text
var rt = lane()
var pki = ArcPointer[TestPki](TestPki())
var model = CoordinatorModel(pki)
var names = List[String]()
names.append("localhost")
var serving = serve_grpc(rt, pki[].server_identity(names), model.copy())
# a client trusting pki[].ca_pem() dials serving.endpoint(); the test thread may call model.approve("host-a"),
# model.script_enroll(...) and model.calls() while the server runs
var done = serving.finish()  # stops the server; done.requests_handled counts the answers written
rt.shutdown()  # every serving is finished before the lane is shut down: a job still polling would hang it
```

`CoordinatorModel(pki)` is the logic of the Rust test coordinator: a row per key, `approve` and `deny` as the operator,
a challenge and a signed poll checked in the order the Rust coordinator checks them (nonce, row, signature), one
certificate issued per approval from the pki's CA, a return after the certificate's `not_after` opens a new episode, and
renewals found by the key of their CSR (the gRPC route sees no client certificate). `CoordinatorModel.double(pki)` is
the scripted double of the Rust gRPC tests with its fixed defaults and no checks. Both answer scripted messages and
statuses first, in call order (`script_heartbeat`, `script_enroll`, `script_poll`, `script_renew`), take persistent knobs
(`set_unsigned_poll_answer`, `set_signed_poll_answer`, `set_answer_id`, `set_nonce_len`, `set_pending_limit`,
`set_renew_refusal`, `set_approve_on_mac_nonce`), lose one reply on request (`lose_reply_of`: the work is done, the
answer is UNAVAILABLE), return the certificate a test hands them (`script_issue`), and record every call (`calls`). A
refusal is a `Refusal`, a gRPC status with the one-token message of the agent proto, which a client reads as
`[grpc:<code>] <token>`.

What the gRPC route does not do, by what komira's `HttpServer` offers at the pin: it asks for no client certificate (a
client that presents one is served and none is recorded), it serves unary calls of the gRPC codec only (anything else is
UNIMPLEMENTED), and a server certificate names DNS names only, so a test dials `localhost`. Every wait of a server is a
count (`max_rounds`, the spin caps), never a clock.

A server presents its certificate alone (`TestPki.server_identity`) or with the CA after it, as a coordinator presents
its chain (`TestPki.server_chain_identity`): a client that reads the CA from the chain, as the enroller's probe does,
needs the second. `serve_grpc` takes the s2n security policy it speaks (`tls_policy`, TLS 1.2 and 1.3 by default), and
`start_hang_up` is a peer that takes a connection and closes it without TLS.
