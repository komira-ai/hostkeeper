# hello in Mojo

The example service of hostkeeper, in Mojo: the port of the Rust program `examples/hello`, module by module, with
its update hook on komira's `hostkeeper_hook` (step H5 of [the design page](../../../docs/design/mojo-hostkeeper.md),
section 6.2). The Rust hello beside it is unchanged; the two keep the same record, so either reads what the other
wrote.

The program `hello`:

- with no arguments, serves on `127.0.0.1:9310` (`--port <PORT>` for another port, 1 to 65535): `GET /readyz`
  answers `200 ready`, or `503 not ready` when started with `--fail-ready`; `GET /version` answers the version
  (`0.1.0`, or `0.1.0-fail-ready` with `--fail-ready`); any other path `404`, any other method `405`;
- `hello --version` prints `hello 0.1.0`; a command line it refuses is printed on standard error, exit status 2;
- `hello update-hook <step> [<artifact>] --params <file>` (or the step first, without `update-hook`) runs one step
  of the update hook: `prepare`, `cutover`, `verify`, `rollback`, `cleanup` or `uninstall`. Its last line of
  standard output is the step's report (`hostkeeper_hook.Report`), and its exit status 0, 1, 2 or 75.

The modules: `cli` (the command line, on `cli_flags`), `server` (the answers and the serve loop, on
`http_server`), `hook` (the six steps), `record` (one file per key in the record directory, locked with
`hostkeeper_hook.Held`), `settings` (the params file, on `toml`), `ports` (the unit commands, run with
`supervisor`, and the probe of the server, over `async_rt`'s TCP stream), `failure` (the reasons and a step
that failed), `version`, `program` (the whole program, which `main/hello_main.mojo` forwards to), `packaged`
(the test build `hello-e2e`, which `main/hello_e2e_main.mojo` forwards to: hello serving the version of the file
`version` beside its executable, so one binary is every version a test packages) and `fakes` (the hook on fake
units and a fake server, and the service the conformance harness changes, for the tests).

## Examples

What the server answers:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hello.server import answer

var ready = answer(True, "/readyz", False)
assert_equal(Int(ready.status), 200)
assert_equal(String(from_utf8_lossy=Span(ready.body)), "ready\n")
assert_equal(Int(answer(True, "/readyz", True).status), 503)
assert_equal(Int(answer(False, "/version", False).status), 405)
```

The test build's answer, with the version its package's file says:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hello.packaged import version_file_of
from hello.server import answer_as

assert_equal(version_file_of("/usr/lib/hello/hello"), "/usr/lib/hello/version")
var version = answer_as(True, "/version", "1.1.0", False)
assert_equal(String(from_utf8_lossy=Span(version.body)), "1.1.0\n")
```

The command line, read:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hello.cli import CallKind, parse

var call = parse(["--port", "8080"])
assert_true(call.kind == CallKind.SERVE)
assert_equal(call.port, 8080)
var hook = parse(["update-hook", "verify", "--params", "params.toml"])
assert_true(hook.kind == CallKind.HOOK)
assert_equal(hook.hook_args[0], "verify")
```

## Build files

`BUCK` builds the package with komira's `mojo_library` and the program with `mojo_binary` (komira is the git
external cell `komira`, `.buckconfig`). `buck2 build //examples/hello/mojo:hello_lib` runs every test of `tests/`
and the examples above, and makes the package only once they all pass; the farm lane builds the package and the
program as part of `//:mojo` (`docs/farm.md`). `coverage_held` holds the package's line coverage at komira's 99%.

`hello_vm` is the test of the test build `hello_e2e` under the real hostkeeper daemon: `buck2 test
//examples/hello/mojo:hello_vm` books a VM of the farm's Linux guest (`//crates/hostkeeper-privileged:vm_guest`), puts the package
`hello_vm_payload` over its root (`vm.bzl`'s `pack_deb`: the daemon, `hello_e2e` and its `lib/`, the test binary of
`crates/hostkeeper-privileged/tests/hello_vm.rs`, its driver and `vm/programs.toml`) and runs the driver as root. hello
is installed, updated to a second version and rolled back from a failing one, with the checks of the Rust hello's
privileged test. It is part of `//:blackbox`, which a release waits for, where the farm books VMs (the organisation's
variable `FARM_VM_PROPERTIES`, which `blackbox.yml` gives buck2; while it is unset the suite holds the contract suites
alone), but not in `blackbox.yml`'s farm-down mode, for a farm outage only, which tests the contract suites alone and
says that this test did not run.
