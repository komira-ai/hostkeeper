"""`hostkeeper_openrc` is the OpenRC side of the hostkeeper daemon in Mojo (docs/design/mojo-hostkeeper.md, step H19): the port of
the Rust crate `hostkeeper-openrc`, each module imported by its path (`from hostkeeper_openrc.manager import state_of`). The
modules:

- `rc_service`: `RcService`, the unit control of an OpenRC host over `rc-service` (stop, start, status), and the check of the name
  of an OpenRC service (`service_name`).
- `manager`: the observer's service manager over `rc-service <service> status`.
- `launcher`, `launcher_parts`: the step launcher, which runs each step as a process group of its own and ends the group at its
  bound; the watch, the readers of `/proc` and the program of a call.
- `testing`: what the package's tests stand on (a clock that moves when it is read, a log, a rig, scripts and processes).
"""
