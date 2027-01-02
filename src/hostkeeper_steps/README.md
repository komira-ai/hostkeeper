# hostkeeper_steps

The update engine in Mojo: the port of the Rust crate `hostkeeper-steps` (`crates/hostkeeper-steps`), step H16 of
[the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is
built and tested beside it, and the switch is a later step. Every module is imported by its path
(`from hostkeeper_steps.record import Record`).

- `runner`, `runner_after`, `runner_window`, `order`, `order_util`, `switch`: `StepRunner`, one update of one service from
  `prepare` to its verdict through a `StepLauncher`, with every move written to the step record first. `order` holds
  `UpdateOrder`, `Bounds`, `RunError` and `AbortHandle`, `switch` the daemon's two ports around the hook's steps
  (`SwitchPort`, `BuiltinPort`; `NoSwitch`, `NoBuiltin`), `runner_window` the verify window and the rollback window,
  `runner_after` what is written and read of the record under its lock and what follows a step (the runner's `Core`).
- `record`, `record_json`, `record_store`, `force`: the step record as values (`Record`, `State`, `Progress`, `Finished`,
  `unit_name`), its JSON both ways (serde_json's pretty bytes out, what serde accepts in), `RecordStore` (read, written
  durably, changed under one lock, with `CrashGate` and `WriteFault` as the tests' seams) and the force journal.
- `resume`: the resume table of the daemon's start (`resume_action`, `resume`).
- `deadman`: `Watch` and `DeadMan`, the bound of the running step enforced from a lane of its own.
- `artifact`, `seal`: the staged release tree (`Staged`, `tree_digest`, the public format of docs/tree-digest.md) and the
  seal of a package version (`Seal`).
- `layout`, `selfupdate`, `handover`, `bad`: the updater's own update. `Layout` is a directory of versions with its
  `current`, `previous` and `next` links (the updater's binaries, or the unpacked versions of one package); `selfupdate`
  is the follow-on and the settlement; `handover` is what a binary's start reads of a hand-over (`at_start`); `bad` is the
  local list of bad versions of the updater.
- `runnable`: a version of the updater's binary directory is one executable file, or a runnable directory
  `versions/<version>/` holding exactly `hostkeeper` (the program, 0755) and `lib/` (regular files, 0755): a Mojo program and
  the runtime libraries its one run path (`@loader_path/lib`, `$ORIGIN/lib` on Linux) finds. `PROGRAM` and `LIBS` are the
  names, `Layout.stage_runnable` stages one, `Layout.program_path` is what runs of a version (the file, or
  `versions/<version>/hostkeeper`, by that real path and never through a link), `Layout.holds` compares a version with a
  verified release, `Layout.check_binary` accepts either kind, and `Staged.check_libs` reads the `lib/` beside a release's
  binary (`ArtifactError.NOT_LIBRARIES` when it is not a directory of regular files); the follow-on stages a directory when
  the release has `lib/` beside its binary. `runnable_probe` (probe/probe_main.mojo) is the small program
  tests/test_runnable_versions.mojo stages and runs from a scratch binary directory, as a directory and as one file.
- `prune`: pruning a package directory to the versions a host keeps (`prune_plan` is the rule, `prune` deletes).
- `launcher`: `StepLauncher`, the port a step is run through, and the values it takes and gives (`StepCall`, `StepExit`,
  `Bound`, `ToolCall`, `ToolExit`, `LaunchError`, ...). The systemd launcher is not part of it.
- `clock`, `capture`, `ceiling`, `reader`: `StepClock`, `BootId` and `Stamp`; `Ring`, the last bytes of a hook's output
  with its last line and standard-error tail; the ceiling on a `prepare` whose manifest bound is 0, read as a deferral;
  `oldest_reader`.
- `fakes`, `rig`: for tests. `FakeClock` (moves when told to), `FakeLauncher` (plays a script), `RunHook` and `HookedFake`
  (an effect a test hangs on a run), `scratch` directories; and `Rig`, the Rust tests' rig: two staged releases, a state
  directory, a clock and a launcher, with the helpers the runner's tests share.
- `maintenance_record`, `maintenance_json`, `maintenance_store` (step H22): the maintenance run record of one host's turn
  (`Kind`, `RunStep`, `KindProgress`, `MaintenanceRecord` and the rules of `check`), its JSON in serde's layout (a format shared
  with the Rust daemon, so every kind is kept, the macOS ones too), and `MaintenanceStore`, which keeps it in the `maintenance`
  directory beside the state directory: `save` is durable and refuses to write over a record of a newer schema or one that does
  not read, `clear_record` sets a corrupt one aside. The store is a handle (its copies share the count of writes) and its test
  seam is the step record's `CrashGate`; the enums are structs over `comptime` Int constants.
- `maintenance_rig`: for tests: names, boot ids and the records of the golden files (`full_record`, `fresh_record`).
- `_sys`, `_json`, `_text` (private): the file layer over komira's `libc`, the one owner of the package's external calls
  (`IoError` is the Rust `io::Error`); serde_json's pretty layout and the field readers of a serde derive over komira's
  `json`; and what Rust's `str` has that Mojo's `String` has not (Unicode trimming, lossy UTF-8).

Not ported in this step: the systemd launcher (`systemd.rs`, `spawn.rs`, the tool run of the systemd side: the daemon's
launchers, steps H19 and H20). The tests of the Rust crate that need it (`systemd*.rs`, `spawn.rs`, `tool_run.rs`,
`systemd_additive.rs`, `systemd_stop.rs`) are not ported either. `unit_name` of `systemd.rs` is, in `record`.

Where the port differs from the Rust, a module's header says so. The decisions that recur:

- A closure becomes a trait or data, since Mojo has no closure a shared state can hold: `CrashGate` and `WriteFault` (the
  record store's test seams), `SwitchPort` and `BuiltinPort` (the runner's `Switch` and `Builtin`), `BeforeConfirm` (the
  settlement's `before_confirm`), `OwnerOf` (who owns a path, for the tree check of `artifact` and `Layout.check_tree_as`), `PruneHook` (`prune_with`'s `at`),
  `RunHook` (the effect and the decision a test hangs on the fake launcher), `CheckFault` (the fault a check of the order is
  given).
- A port is a type parameter, not a boxed trait object: `StepRunner[L, C, S, B]` over a launcher, a clock, a switch and a
  built-in port, `DeadMan[L, C]`. Launchers, clocks and fakes are handles: their copies share what they hold, as the Rust
  `Arc` does, through std's `ArcPointer`, so the runner and the dead-man hold the same launcher.
- `Finished`, the verdict and reason an update ends with, is in `record` (it is `runner.rs`'s in Rust): `selfupdate`'s follow-on
  takes it, and the runner stands above both. `SelfUpdateError` and `Settled` are in `layout` for the same reason (no cyclic
  imports).
- Rust's `impl Layout` in `prune.rs` is free functions in `prune` taking the `Layout` (`prune_inputs`, `prune`,
  `prune_with`, `delete_version`).
- `DeadMan` has no `spawn`: komira has no thread handle at this commit, so the daemon runs `DeadMan.run()` on its dead-man lane
  and the tests run it with komira's `fork_join`.
- `handover.at_start` only decides: it raises the start count durably and answers `AtStart.exec(binary, starts)`; the
  daemon makes the `execve` and calls `exec_failed` when it returns.
- An enum with data is a struct with a `kind` (`comptime` constants) and the fields of every kind, a static constructor per
  variant and `write_to` writing the Rust `Display`; an error enum is one struct the same way.

Every error writes the Rust text word for word, but where only a library's own message differs (an operating-system error,
komira `json`'s parse message). A clock, a launcher and every fake is a handle. The public functions take and return owned
values only; no raw pointers. The package owns its external calls (`fsync`, `usleep`, `mkfifo`) in one module, `_sys`;
everything else is komira's `libc`.

The tests run on Linux and on a Mac (the darwin build of this package). Where a Mac differs, the test says so and keeps its
assertion: an operating-system error number is the platform's own (`unlink` of a directory is EISDIR on Linux and EPERM on a
Mac; a directory that is not empty is 39 and 66); no two names of a directory differ only in case (APFS keeps them as one);
a test that needs a set-user-id, set-group-id or sticky bit on a file (`fakes.keeps_mode_bits`) or a directory whose name is
not UTF-8 says why it does not run where the file system drops the bit or refuses the name, and runs everywhere else.

## Examples

A stamp measures the time since it was taken, under the same boot, and nothing once the host has booted again (the clock
here is the fake the tests use; its boot id is set by hand):

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.fakes import FakeClock

var clock = FakeClock()
var stamp = Stamp.now(clock)
clock.advance(40)
assert_equal(stamp.elapsed_secs(clock).value(), UInt64(40))
assert_equal(stamp.to_json(), '{"boot_id":"boot-a","mono_secs":1000}')
clock.reboot("boot-b")
assert_false(Bool(stamp.elapsed_secs(clock)))
```

A boot id is a UUID of five groups of hexadecimal digits, and anything else is refused with what was read:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_steps.clock import BootId

var refused = String()
try:
    _ = BootId.uuid("the kernel's boot_id file", "boot-1\n")
except e:
    refused = String(e)
assert_equal(refused, 'the boot id read from the kernel\'s boot_id file is not a UUID: "boot-1"')
```

A ring keeps the last bytes of a hook's output; the last line that is not blank is its report, and the tail of standard
error is at most 20 lines of 200 bytes:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_steps.capture import Ring

var out = Ring()
var text = String('starting\n{"reason":"ok_now"}\n\n')
out.push(text.as_bytes())
assert_equal(out.last_line().value(), '{"reason":"ok_now"}')

var err = Ring()
var said = String("first\r\n\r\nsecond  \nthird")
err.push(said.as_bytes())
var tail = err.tail_lines()
assert_equal(len(tail), 3)
assert_equal(tail[1], "second")
```

What a launcher hands its log after a run is a `Captured`: the exit code (none when a signal ended the step) and the two
rings. Its text gives the sizes, not the bytes; `NoLog`, the log of a launcher that keeps none, takes it and does nothing:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.step_log import Captured, NoLog

var stdout = Ring()
stdout.push(String("ok\n").as_bytes())
var captured = Captured(Optional[Int](0), stdout^, Ring())
assert_equal(String(captured), "Captured { code: Some(0), stdout: 3 bytes, stderr: 0 bytes }")
assert_true(captured == captured.copy())
NoLog().log("hostkeeper-update.service", captured)
```

A launcher that runs no tool says so in the Rust words:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_steps.launcher import ToolCall, ToolEnv, ToolNetwork, no_tool

var call = ToolCall("web", "updater-web-install-1", "/usr/bin/dpkg", List[String](), 600, ToolNetwork.OFFLINE, None, None, List[ToolEnv]())
assert_equal(String(no_tool(call)), "the hook did not start: this launcher runs no tool, so /usr/bin/dpkg for web did not start")
```

A `prepare` whose manifest bound is 0, stopped at the ceiling, is read as a deferral:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_hook import Step
from hostkeeper_steps.ceiling import read
from hostkeeper_steps.launcher import StepExit

var stopped = read(0, Step.PREPARE, StepExit(None, None, List[String]()), True)
assert_equal(stopped.code.value(), 75)
assert_equal(stopped.last_line.value(), '{"reason":"prepare_ceiling"}')
```

The pretty layout of a step record is serde_json's, two spaces to a level and `{}` for an empty object:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_steps._json import parse, to_pretty_text

assert_equal(to_pretty_text(parse('{"a":[1,2],"b":{}}')), '{\n  "a": [\n    1,\n    2\n  ],\n  "b": {}\n}')
```

The digest of a tree is the SHA-256 of one record per entry below it, in the byte order of their names; a tree of
`VERSION` and `bin/hook` has this digest, whatever the machine (docs/tree-digest.md):

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from runtime_paths import test_tmpdir
from hostkeeper_steps._sys import chmod, join, mkdir
from hostkeeper_steps.artifact import tree_digest
from hostkeeper_steps.fakes import scratch

var tree = scratch(test_tmpdir(), "readme_digest")
chmod(tree, 0o755)
mkdir(join(tree, "bin"))
chmod(join(tree, "bin"), 0o755)
with open(join(tree, "bin/hook"), "w") as hook:
    hook.write("#!hook\n")
chmod(join(tree, "bin/hook"), 0o555)
with open(join(tree, "VERSION"), "w") as version:
    version.write("2.0.0\n")
chmod(join(tree, "VERSION"), 0o444)
chmod(join(tree, "bin"), 0o555)
var digest = tree_digest(tree)
chmod(join(tree, "bin"), 0o755)
assert_equal(digest, "f5bc6d1e5400b1db4138cafc7349424d6ddfc966ee06fe95840acc9dca63f1d6")
```

A step record is saved durably and loaded again, and the file it was saved as is serde_json's pretty layout of the record,
byte for byte:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from runtime_paths import test_tmpdir
from hostkeeper_hook import Step
from hostkeeper_steps._sys import join, read_file
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.fakes import FakeClock, scratch
from hostkeeper_steps.record import HookSel, Loaded, Progress, RECORD_FILE, Record, State
from hostkeeper_steps.record_json import record_to_pretty
from hostkeeper_steps.record_store import RecordStore

var dir = scratch(test_tmpdir(), "readme_record")
var clock = FakeClock()
var rec = Record(
    1,
    "svc",
    "2.0.0",
    "ab",
    "cd",
    None,
    3,
    join(dir, "params.toml"),
    Step.PREPARE,
    1,
    State.running(Stamp.now(clock), 600),
    HookSel
    .NEW,
    Progress(),
)
var store = RecordStore(dir)
store.save(rec)
var loaded = store.load()
assert_equal(loaded.kind, Loaded.CURRENT)
assert_true(loaded.record.value() == rec)
assert_true(read_file(join(dir, RECORD_FILE)) == record_to_pretty(rec))
```

At a binary's start, a directory with no hand-over waiting says so, and nothing is written (`at_start` only decides; the
daemon makes the exec when it answers `AtStart.exec`):

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from runtime_paths import test_tmpdir
from hostkeeper_steps._sys import join
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.handover import AtStart, at_start
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.record_store import RecordStore

var dir = scratch(test_tmpdir(), "readme_handover")
var layout = Layout.new(join(dir, "bin"))
assert_true(at_start(layout, RecordStore(dir), "1.4.0") == AtStart.not_pending())
```

The runner walks an order through the launcher it is given; with the fake launcher every step succeeds, and one update
ends `Succeeded` with its four steps run and the record closed (the rig stages two releases and a state directory; a place
the rig cannot stand in is skipped, as the tests skip it):

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from runtime_paths import test_tmpdir
from hostkeeper_steps.record import State
from hostkeeper_steps.rig import Rig, check_finished, expect_steps, ok_finished

var rig = Rig.new(test_tmpdir(), "readme_run")
if rig.place_is_open():
    return
check_finished(rig.runner().run(rig.order()), ok_finished())
expect_steps(rig.fake, "prepare cutover verify cleanup")
assert_equal(rig.record().state.kind, State.FINISHED)
```

After a crash, `resume_action` is the cell of the resume table for the record the daemon finds: a `cutover` found
`running` is stopped by name and run again when the host did not reboot, and after a reboot is rolled back before the
commit, or continued with the next step once a step has committed:

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from hostkeeper_hook import Phase, Step
from hostkeeper_steps.clock import Stamp
from hostkeeper_steps.fakes import FakeClock
from hostkeeper_steps.record import HookSel, Progress, Record, State
from hostkeeper_steps.resume import ResumeAction, resume_action

var clock = FakeClock()
var rec = Record(
    1,
    "svc",
    "2.0.0",
    "ab",
    "cd",
    None,
    3,
    "/state/svc/params.toml",
    Step.CUTOVER,
    1,
    State.running(Stamp.now(clock), 600),
    HookSel
    .NEW,
    Progress(),
)
assert_true(resume_action(rec, False) == ResumeAction(ResumeAction.STOP_UNIT_AND_RERUN))
assert_true(resume_action(rec, True) == ResumeAction.rollback_then_failed(Phase.BEFORE_COMMIT))
rec.progress.committed = True
assert_true(resume_action(rec, True) == ResumeAction(ResumeAction.RESTART_NEW_RELEASE_CONTINUE_NEXT))
```

The prune rule is a pure function of what a package directory holds: it keeps the versions `current` and `previous` name
and the protected ones, and deletes every other:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_steps.prune import PruneInputs, prune_plan

var inputs = PruneInputs()
inputs.versions.append("1.0.0")
inputs.versions.append("1.1.0")
inputs.versions.append("1.2.0")
inputs.versions.append("1.3.0")
inputs.current = Optional[String]("1.3.0")
inputs.previous = Optional[String]("1.2.0")
inputs.protected.pinned.append("1.0.0")
var plan = prune_plan(inputs)
assert_equal(len(plan.keep), 3)
assert_equal(plan.keep[0], "1.0.0")
assert_equal(plan.keep[2], "1.3.0")
assert_equal(len(plan.delete), 1)
assert_equal(plan.delete[0], "1.1.0")
```

