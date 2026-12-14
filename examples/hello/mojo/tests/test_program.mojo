# =============================================================================
# hello tests: the whole program, run as a child of this binary (port of the
# tests of examples/hello/src/main.rs and tests/cli.rs).
# =============================================================================
#
# The package's `run` with a command line, as the program `hello` runs it: what it
# prints where, and its exit status. The hook runs here on the machine's
# ports, so only what happens before a unit or the server is touched is
# asked: the refusals, and a record directory the machine's check refuses.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os import makedirs
from std.sys import argv, exit
from std.testing import TestSuite, assert_equal, assert_true

from supervisor import ChildSpec, Supervisor

from hello import run

comptime _CHILD = "--hello-program-child"


@fieldwise_init
struct _Run(Movable):
    var stdout: String
    var stderr: String
    var code: Int


def _run(args: List[String]) raises -> _Run:
    var spec = ChildSpec(String(argv()[0]))
    spec.with_arg(String(_CHILD))
    for i in range(len(args)):
        spec.with_arg(args[i])
    var sup = Supervisor()
    assert_true(sup.spawn(spec) > 0, "the child did not start")
    var printed = sup.drain_both(sup.stdout_fd(), sup.stderr_fd())
    var info = sup.wait_exit()
    sup.close()
    assert_equal(Int(info.signal), -1)
    return _Run(printed[0], printed[1], Int(info.exit_code))


def _env_line(var detail: String) -> String:
    return (
        '{"class":"environment","detail":"' + detail
        + '","promotion_pending":false,"reversible":true}\n'
    )


def test_version_prints_the_version() raises:
    var r = _run(["--version"])
    assert_equal(r.code, 0)
    assert_equal(r.stdout, "hello 0.1.0\n")
    assert_equal(r.stderr, "")


def test_a_refused_command_line_exits_2_on_stderr() raises:
    var r = _run(["--port", "0"])
    assert_equal(r.code, 2)
    assert_equal(r.stdout, "")
    assert_true(r.stderr.startswith("error: invalid value '0' for '--port <PORT>'"))


def test_the_hook_refuses_a_line_without_a_step() raises:
    var r = _run(["update-hook"])
    assert_equal(r.code, 2)
    assert_equal(r.stdout, _env_line("no step given"))
    assert_equal(r.stderr, "hello update-hook: no step given\n")
    r = _run(["update-hook", "drain"])
    assert_equal(r.code, 2)
    assert_equal(r.stdout, _env_line('unknown step \\"drain\\"'))


def test_the_hook_refuses_its_usage_errors() raises:
    assert_equal(_run(["prepare"]).stdout, _env_line("prepare needs the staged release directory"))
    assert_equal(_run(["cutover", "--params"]).stdout, _env_line("--params needs a file"))
    assert_equal(
        _run(["cutover", "--params", "a", "--params", "b"]).stdout,
        _env_line("--params given twice"),
    )
    assert_equal(_run(["cutover", "x"]).stdout, _env_line('unexpected argument \\"x\\"'))


def test_a_step_needs_a_params_file_it_can_read() raises:
    var r = _run(["cutover"])
    assert_equal(r.code, 1)
    assert_equal(r.stdout, _env_line("the step needs --params <file>"))
    var absent = test_tmpdir() + "/absent.toml"
    r = _run(["update-hook", "cutover", "--params", absent])
    assert_equal(r.code, 1)
    assert_true(r.stdout.startswith(
        '{"class":"environment","detail":"cannot read the params file ' + absent + ': '
    ))


def test_a_record_directory_that_is_not_roots_is_refused() raises:
    var dir = test_tmpdir() + "/program"
    makedirs(dir, exist_ok=True)
    with open(dir + "/params.toml", "w") as f:
        f.write('units = "systemd"\nport = 9310\nrecord_dir = "' + dir + '/record"\n')
    var r = _run(["update-hook", "cutover", "--params", dir + "/params.toml"])
    assert_equal(r.code, 1)
    assert_true(r.stdout.startswith(
        '{"class":"environment","detail":"cannot open the record directory ' + dir + '/record: '
    ), r.stdout)


def main() raises:
    var args = argv()
    if len(args) > 1 and String(args[1]) == _CHILD:
        var rest = List[String]()
        for i in range(2, len(args)):
            rest.append(String(args[i]))
        exit(run(rest))
    TestSuite.discover_tests[__functions_in_module()]().run()
