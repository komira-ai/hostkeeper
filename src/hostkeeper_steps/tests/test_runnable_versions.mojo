# =============================================================================
# test_runnable_versions.mojo -- a Mojo program staged as a runnable directory version of the binary directory
# runs where its libraries are, through no library path (docs/design/mojo-hostkeeper.md, step H33).
# =============================================================================
#
# WHAT IT MEASURES. The test stages the runnable directory of a built Mojo program (`runnable_probe`, probe/probe_main.mojo,
# the test's data `probe/`: the program and the `lib/` of the Mojo runtime libraries beside it, its one run path
# `$ORIGIN/lib` on Linux and `@loader_path/lib` on macOS) into a scratch binary directory with `Layout.stage_runnable`, and
# runs it as a child whose environment is closed (one variable, `PROBE_ENV`; the test gate sets `LD_LIBRARY_PATH` and
# `DYLD_LIBRARY_PATH` for the test itself, and the child must not inherit them: a child with no entry at all would inherit the
# test's whole environment, komira's `supervisor` reads an empty list as "inherit"). Three questions, one test each:
#
#   * `test_a_runnable_directory_version_runs_by_its_program_path`: the program path of the version
#     (`Layout.program_path`, `versions/<v>/hostkeeper`) starts, exits 0 and prints `runnable probe`.
#   * `test_a_runnable_directory_version_runs_through_the_links`: `<dir>/current/hostkeeper` and `<dir>/next/hostkeeper`, run
#     through the links that name `versions/<v>`, start too: the loader resolves `$ORIGIN` or `@loader_path` to the real
#     version directory. The test asserts that they do; the daemon runs the program by its real path all the same
#     (`Layout.program_path`), and this is what tells whether that matters.
#   * `test_the_same_program_as_one_file_does_not_run`: the same program staged as ONE FILE (`Layout.stage`) does not exit 0
#     with a closed environment, its libraries are not beside it: why a version that has libraries is a directory.
#
# One line per run is printed to the standard output (`runnable_probe <run>: exit_code=... signal=... timed_out=...
# stdout=... stderr=...`), so the build log shows the measurement. A darwin build of `hostkeeper_steps`
# (`--target-platforms //platforms:darwin_arm64`) runs this test on a farm Mac.
#
# No timing is asserted: the limit of a run (`_LIMIT_MS`) is only what ends a child that hangs.
#
# Files read, staged from //src/hostkeeper_steps:runnable_probe[runnable] under probe/: the program and lib/.
# =============================================================================

from libc.path_calls import FileKind
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from supervisor import ChildSpec, RunOutput, run_with_timeout

from hostkeeper_config import debug_str

from hostkeeper_steps._sys import chmod, join, list_entries, list_names, real_path
from hostkeeper_steps.fakes import scratch
from hostkeeper_steps.layout import Layout

comptime _LIMIT_MS = 60_000
"""What ends a run that hangs: a run that is over at once is never this."""
comptime _PROBE_SAYS = "runnable probe\n"
"""What the probe prints."""


def _dir(name: String) raises -> String:
    """A new empty directory of the test, at its real path and at 0755."""
    var dir = real_path(scratch(test_tmpdir(), "rv_" + name))
    chmod(dir, 0o755)
    return dir^


def _program() raises -> String:
    """The probe's program in the staged runnable directory `probe/`: the one entry beside `lib`."""
    var programs = List[String]()
    for name in list_names("probe"):
        if name != "lib":
            programs.append(name)
    assert_equal(len(programs), 1, "probe/ holds the program and lib/")
    return join("probe", programs[0])


def _libs() raises -> List[String]:
    """The files of `probe/lib`, by path (a link is a file of its own name here: staging copies what it names)."""
    var libs = List[String]()
    for entry in list_entries("probe/lib"):
        assert_true(entry.stat.kind != FileKind.DIRECTORY, "probe/lib holds a directory: " + entry.path)
        libs.append(join("probe/lib", entry.path))
    assert_true(len(libs) > 0, "probe/lib holds the runtime libraries")
    return libs^


def _run(label: String, program: String) raises -> RunOutput:
    """Runs `program` with a closed environment, prints what happened on one line, and gives the result."""
    var spec = ChildSpec(program)
    var env = List[String]()
    env.append("PROBE_ENV=closed")
    spec.set_env(env^)
    var done = run_with_timeout(spec^, _LIMIT_MS, 4096)
    print(
        "runnable_probe "
        + label
        + ": exit_code="
        + String(done.exit.exit_code)
        + " signal="
        + String(done.exit.signal)
        + " timed_out="
        + String(done.timed_out)
        + " stdout="
        + debug_str(done.stdout)
        + " stderr="
        + debug_str(done.stderr)
    )
    assert_false(done.timed_out, label)
    return done^


def _says_the_probe(label: String, done: RunOutput) raises:
    """The run exited 0 and the probe printed its line."""
    assert_equal(done.exit.exit_code, Int32(0), label)
    assert_equal(done.stdout, String(_PROBE_SAYS), label)


# Proves the program of a runnable directory version, run by its own path (`Layout.program_path`) with a closed environment,
# finds its libraries beside it: exit 0 and `runnable probe`. Catches a staging that leaves `lib/` out, at the wrong mode, or
# under another name, and a program path that is not the directory's `hostkeeper`.
def test_a_runnable_directory_version_runs_by_its_program_path() raises:
    var s = _dir("program")
    var layout = Layout.new(join(s, "bin"))
    layout.stage_runnable("1.0.0", _program(), _libs())
    layout.switch("1.0.0")
    layout.set_next("1.0.0")
    assert_equal(layout.program_path("1.0.0"), join(layout.dir(), "versions/1.0.0/hostkeeper"))
    _says_the_probe("program", _run("program " + layout.program_path("1.0.0"), layout.program_path("1.0.0")))


# Proves the links that name a version do not hide its libraries from the loader: `<dir>/current/hostkeeper` and
# `<dir>/next/hostkeeper` run as the program path does, so `$ORIGIN` or `@loader_path` is the real version directory. Catches a
# loader that expands its run path from the link's directory, where no `lib/` is (then a daemon that runs a link fails, and the
# program path is the only way).
def test_a_runnable_directory_version_runs_through_the_links() raises:
    var s = _dir("links")
    var layout = Layout.new(join(s, "bin"))
    layout.stage_runnable("1.0.0", _program(), _libs())
    layout.switch("1.0.0")
    layout.set_next("1.0.0")
    _says_the_probe("current", _run("current " + layout.current_path(), join(layout.current_path(), "hostkeeper")))
    _says_the_probe("next", _run("next " + layout.next_path(), join(layout.next_path(), "hostkeeper")))


# Proves why a version that has libraries is a directory: the same program staged as one file (`Layout.stage`) is not beside its
# `lib/`, and with a closed environment it does not exit 0. Catches a build whose program needs no library, which would make
# the directory needless, and a test that leaks the test gate's library path to the child.
def test_the_same_program_as_one_file_does_not_run() raises:
    var s = _dir("file")
    var layout = Layout.new(join(s, "bin"))
    layout.stage("2.0.0", _program())
    assert_equal(layout.program_path("2.0.0"), join(layout.dir(), "versions/2.0.0"))
    var done = _run("file " + layout.program_path("2.0.0"), layout.program_path("2.0.0"))
    assert_true(done.exit.exit_code != Int32(0), "a program of one file has no libraries beside it")
    assert_true(done.stdout != String(_PROBE_SAYS), "a program of one file has no libraries beside it")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
