# hostkeeper_coordinator_ssh

The SSH certificate authority of the coordinator in Mojo: the port of `ssh_cert`, `ssh_operators`, `ssh_ledger` (with its Postgres
rows), `ssh_sign`, `ssh_ca` and `config_ssh` of the Rust crate `hostkeeper-coordinator`, step H13 of [the design page](../../docs/design/mojo-hostkeeper.md).
The Rust crate stays the one a release ships; this package is built and tested beside it. The tunnel half (below) is the port of `ssh_book`, `ssh_tunnel`, `ssh_access` and `ssh_heartbeat`; the terminal half is the port of `ssh_client`, `ssh_terminal` and `ssh_terminal_route` (below). Each name is imported from the module that defines it (`from hostkeeper_coordinator_ssh.ssh_cert import CaKey`).

- `ssh_cert`: the CA's key (`CaKey`, read from the private key file `ssh-keygen` writes, one key or two, made by `generate`), the
  public key line and its fingerprint, the operator's key of each type the CA signs (Ed25519, ECDSA P-256, RSA of 3072 bits or
  more, `parse_user_key`) and the certificate `sign_user` writes. A certificate equals the Rust one for the same inputs: the
  fixture `crates/hostkeeper-coordinator/tests/fixtures/ssh_cert` holds the bytes both are tested against.
- `ssh_operators`: the operators file (`Operators`: who may reach which class of host).
- `ssh_ledger`: the `Ledger` trait, the audit chain (`chain_hash`, the detail JSON), `ssh_ledger_memory` (`MemoryLedger`),
  `ssh_ledger_pg` (`PgLedger` over the coordinator's Postgres, and `append` that the tunnel book shares), `ssh_ledger_any`
  (`AnyLedger`: the closed set of the two), `ssh_ledger_conformance` (the one suite both pass).
- `ssh_sign`: `Signing`, `ssh_sign_user_cert` and `ssh_revoke`: the operator's calls.
- `ssh_ca`: the owner's offline verbs `ssh_ca_init` and `ssh_ca_sign`; the program is step H14's.
- `config_ssh`: `SshFlags` (the flags' defaults and ranges) and `ssh_signing` (the start and its errors).
- `ssh_book`: the `Book` trait (the tunnels' rows and the host's address and keys), its types and the audit detail JSON;
  `ssh_book_memory` (`MemoryBook`), `ssh_book_pg` (`PgBook`, which shares the ledger's chain), `ssh_book_any` (`AnyBook`) and
  `ssh_book_conformance` (the one suite both pass).
- `ssh_host_port`: the connection to a host's sshd (`TcpHost`, `HostConn`) and the `Dialer` (the real TCP one, or a scripted one). The real dial is bounded by `--ssh-dial-timeout-s` and runs on the calling lane (the Rust dials on a task under a timeout); where it runs is for step H14's lanes to decide.
- `ssh_tunnel`: `Tunnels` (the registry and its limits) and the relay as a state machine the caller steps (`run`): no thread, no timer,
  the time is the `now` it is given. The client's frames are offered to it (`offer_frame`) and its answers taken (`take`); the h2
  serve that connects them to a client is step H14's. `ssh_tunnel_poll`: the poll (`poll_once`, `poll_tick`) and the drain.
- `ssh_access`: `Ssh/Tunnel` (its opening), `Ssh/HostKeys`, `Ssh/PinHostKeys` and `hear_ssh` (what a heartbeat tells the book), as functions.
- `ssh_heartbeat`: the access a heartbeat's answer carries (`ssh_access_for`, `generation`) and the report a daemon sends (`hear_ssh_report`, `kept`).
- `ssh_client`: the terminal's SSH client over komira's sans-IO `ssh_client`: the terminal's key (`key_from_seed`), the words of `OpenError`
  and `Bridge`, the terminal's end of a tunnel (the client's bytes offered to the tunnel as frames, the tunnel's frames given to the client).
  The pinned host key is checked by the client before any credential, and the user certificate is the one the coordinator's CA signed.
- `ssh_terminal`: the terminal run after the WebSocket upgrade, a state machine the caller steps (`Terminal.step`) over the fleet's
  `PollStream` of the browser: the first message, the signing, the tunnel, the relay of bytes and resizes, and every cause the browser is
  told (`closed_text`). `ssh_terminal_route`: the decision of `GET /v1/ssh/terminal` as a function of the parts of the request
  (`terminal_route`), which the api step reads out of its requests and answers.
- `ssh_testing`, `ssh_testing_rig`, `ssh_tunnel_rig`, `ssh_testing_sshd` (a scripted sshd over an in-memory pair) and `ssh_terminal_rig`: what
  the tests of this package share.

A key the CA made signs a certificate that says what it was given, and the audit chain hashes a line after its predecessor:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_coordinator_ssh.ssh_cert import CaKey, Spec, parse_user_key
from hostkeeper_coordinator_ssh.ssh_ledger import Line, genesis, chain_hash
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY, ED25519_PRINT

var parsed = parse_user_key(String(ED25519_KEY))
assert_equal(parsed.fingerprint, String(ED25519_PRINT))

var first = chain_hash(genesis(), Line(1_800_000_000, "alice", "ssh_denied", Optional[String](), "{\"why\":\"x\"}"))
assert_equal(len(first), 32)
```

An operator the file lists asks for a certificate for one host; the CA signs it and the ledger keeps the line (the rig of `ssh_testing_rig`
is the memory ledger, three enrolled hosts and the operators file in a scratch directory):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_proto.ssh import SignUserCertRequest

from hostkeeper_coordinator_ssh.ssh_sign import ssh_sign_user_cert
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY, read_cert
from hostkeeper_coordinator_ssh.ssh_testing_rig import NOW, OPERATORS, Tune, World, operator_caller

var world = World("readme_sign", Optional[String](String(OPERATORS)), Tune())
var answer = ssh_sign_user_cert(
    world.ssh, operator_caller(), SignUserCertRequest(String(ED25519_KEY), "look at a log", "node-07"), world.hosts
)
assert_equal(answer.key_id, "operator/1")
assert_equal(answer.expires_unix, NOW + 3600)
var cert = read_cert(answer.certificate, 1)
assert_true(cert.well_formed)
assert_equal(cert.principals[0], "hk-host-node-07")
```
