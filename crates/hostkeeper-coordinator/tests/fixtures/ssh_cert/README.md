# SSH certificates written by the Rust coordinator

A certificate the SSH user CA signs, for each operator key type, from fixed inputs: the bytes the Rust coordinator writes, which
the Mojo package `src/hostkeeper_coordinator_ssh` must write too (design rule B8: each reads what the other wrote, and a
certificate of one equals a certificate of the other for the same inputs). The Rust test
`ssh_cert_tests::a_certificate_equals_the_shared_fixture_for_each_key_type` holds these files to what `CaKey::generate` and
`CaKey::sign_user` write; the Mojo test `tests/test_cert_rust_fixture.mojo` reads the same files (`test_data`) and holds its
writer and its signer to the same bytes.

**No private key is committed.** The test CA key is made from the bytes 1 to 32 (the seed) and 33 to 36 (the check number): each
test derives it from them, writes its private key file as `ssh-ca init` does and reads it back. The fixture holds the key's public
line only (`ssh_user_ca.pub`). The operators' keys are the public keys `ssh-keygen` made for the Rust tests (`operator_*.pub`): no
private half of them is here.

| file | what |
|---|---|
| `ssh_user_ca.pub` | the public key line of the test CA key, read back from the private key file that key's `ssh-ca init` writes from a counting random source (comment `hostkeeper-ssh-user-ca` in that file). |
| `operator_ed25519.pub`, `operator_ecdsa.pub`, `operator_rsa.pub` | an operator's public key of each type the CA signs (Ed25519, ECDSA P-256, RSA of 3072 bits), one line each. |
| `inputs.txt` | `key=value` lines: the `serial`, the `operator`, the `host_id`, the time `issued_unix`, the `ttl_secs` and the 32 byte `nonce_hex`. The key id is `<operator>/<serial>`, the principal `hk-host-<host_id>`, the certificate valid from `issued_unix - 60` to `issued_unix + ttl_secs + 1`. |
| `expected_ed25519.cert`, `expected_ecdsa.cert`, `expected_rsa.cert` | the certificate line the Rust CA writes for each key without its leading type name, with a newline at the end (the hygiene lint reads that name as an e-mail address, so no file holds it). Each test builds the name in two pieces and holds the line's first word to it; `ssh-keygen -L -f` reads a file once the type name and a space are put in front of it. |

To move the fixture (a change of the certificate format, which is a change of a shipped format and needs B8's review), run the Rust
test: a file that is missing or differs fails it and prints what the file must hold, exactly; the file is that output.
