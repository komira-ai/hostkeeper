"""hostkeeper_launchd: the launchd side of hostkeeper on a Mac, a port of crates/hostkeeper-launchd.

- `label`: `Label`, the reverse-DNS label of a job, and `Label.from_unit` for a step unit.
- `plist`: the plists of the daemon, a step and a service, byte for byte as the Rust renders them.
- `launchctl`: `Launchctl` (a `launchctl` run), `LaunchctlProcess`, the parse of `launchctl print`, `print_job` and `bootout_job`.
- `manager`: `LaunchdServiceManager`, the observer's service manager over `launchctl print`.
- `procid`: `LaunchdProcessProbe`, the observer's process probe over `PidInfo` and `FileIdentity`.
- `bootid`: `SysctlBootId`, the boot id from `kern.bootsessionuuid`.
- `unit_control`: `LaunchdUnitControl`, the linking side's `UnitControl` over `launchctl`.
- `launcher`: `LaunchdLauncher`, the `StepLauncher` that runs each step as a transient launchd job.
- `postinstall`: the installer package's postinstall script.
- `stdin_process`: `StdinRun`, `StdinProcess` (a program with input on its standard input), `run_ok` and `FakeStdinRun`.
- `testing`: the fakes (`FakeLaunchctl`, `FakeLaunchd`, `FakePace`, `KeptLog`, `FakePidInfo`, `FakeFileIdentity`).
- `device_check`: the checks of the device program `launchd_device`.
"""
