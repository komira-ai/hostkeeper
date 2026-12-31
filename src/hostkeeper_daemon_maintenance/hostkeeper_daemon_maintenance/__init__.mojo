"""`hostkeeper_daemon_maintenance` is the daemon's maintenance turn in Mojo (docs/design/mojo-hostkeeper.md, step H22): the port of
the maintenance modules of the Rust crate `hostkeeper-daemon` (crates/hostkeeper-daemon), module by module, each imported by its
path (`from hostkeeper_daemon_maintenance.texts import split_whitespace`); README.md lists what the package holds and the decisions
of the port. The package sits below `hostkeeper_daemon`, which builds on it. The modules of its foundation:

- `tool_runner`: a program run to its end under a deadline (`ToolRunner`, `ProcessToolRunner`, `FakeToolRunner`) and the reasons a
  run is judged by; `ProcessToolRunner.in_c_locale()` is the runner every program of the package runs on.
- `texts`, `versions`: the `str` and integer helpers of Rust's standard library that the parsers use, and the comparison of two
  versions.
- `report_bounds`, `collect_proto`: the 21 bounds of a maintenance report and `check_report`, and the makers of the generated
  maintenance messages.
- `linux_scope`, `look_ports`, `unix_source`: the scope of a Linux look, the ports a look is made over, and the clock.
- `probe_file`: the file a Mac probe leaves for the next report.
- `collect`, `collect_root`, `collect_listing`: what a look is made under and what a collector gives, the directory a collector
  reads the host's paths under, and a package manager's listing with the wait for its lock.
"""
