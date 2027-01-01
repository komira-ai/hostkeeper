"""`hostkeeper_link` is the heartbeat loop of the hostkeeper daemon and its links to the coordinator in Mojo
(docs/design/mojo-hostkeeper.md, step H18). The port of the Rust crate `hostkeeper-link` (crates/hostkeeper-link), module by
module, each imported by its path (`from hostkeeper_link.order import Order`); README.md lists what each holds, what is not
ported and the decisions of the port. The modules:

- `names`, `order`, `order_job`: the typed words of an order (order id, reason, package digest), the order, its verdict and the
  reply, and the job a worker runs for an order, with the slot its verdict comes back in.
- `words`, `beat`, `beat_json`: the features, the heartbeat with the facts of every service, its size-measuring JSON and the
  bound `fit` keeps (`words` and `beat_json` are below `beat`: Mojo has no cyclic imports).
- `ports`, `port_traits`: the values the ports speak in (`LinkError`, `ClientIdentity`, `Observation`, ...) and the traits of the
  ports of the loop, with the one `LoopPorts` bundle the loop takes.
- `repositories`, `host_facts`: the repository set and the host facts the coordinator pushes, as plain data.
- `deferral`, `book`: the deferral of an order the host declined, its file and the book that keeps them.
- `heartbeater`, `heartbeater_take`, `heartbeater_features`: the loop: a heartbeat every period, the reply taken, the orders
  handed to the executor, the verdicts sent until acknowledged.
- `wire_map`, `proto_map`: the loop's heartbeat and reply as the frozen JSON route and the gRPC route carry them.
- `trust`, `stream_io`, `http_answer`, `mtls`, `grpc_call`, `grpc`, `negotiated`, `reach`, `dial`, `pki`: the links to the
  coordinator over mutual TLS (JSON, gRPC, and the one that chooses), the addresses they dial, and the certificate source.
- `probe`, `prerequisites`: the values and ports of the Remote Login probe's report and of the host prerequisites (their code is in
  `hostkeeper_daemon_mac` and `hostkeeper_daemon`; the heartbeat does not carry them yet).
- `fakes`, `fakes_ports`, `fakes_dispatch`: the fakes of every port, for tests.
- `_errors`, `_json_out`: the komira failure texts in the vocabulary of the Rust crate, and compact JSON text as serde_json
  writes it (private).

Not ported: see README.md ("Not ported").
"""
