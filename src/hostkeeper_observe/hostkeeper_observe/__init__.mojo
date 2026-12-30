"""`hostkeeper_observe` is the service observer of the hostkeeper daemon in Mojo (docs/design/mojo-hostkeeper.md, step H19). The
port of the Rust crate `hostkeeper-observe` (crates/hostkeeper-observe), module by module, each imported by its path
(`from hostkeeper_observe.observer import Observer`); README.md lists what each holds and the decisions of the port. The modules:

- `observe`, `observer`: the values of an observation (`ServiceInput`, `ServiceState`, `VersionView`, `HealthView`,
  `Observation`) and the observer that makes one from the four ports.
- `beat`, `restarts`: the heartbeat's health of an observation, and the window that counts the recent restarts of a service.
- `ports`, `error`, `limits`: the ports (`ServiceManager`, `ProcessProbe`, `HealthClient`, `ExpectedExe`, `CommandRunner`)
  with the values they answer with, their errors, and the limits and digests shared by all.
- `url`, `health`: the health URL and the HTTP probe over a `Connect`.
- `systemd`, `command`, `proc`, `socket`: the real adapters: `systemctl show`, the bounded child process, `/proc`, and the
  stale registration socket.
- `fake`, `fake_io`: the fakes of every port and of the transport, for the tests of this package and the daemon's.
"""
