# =============================================================================
# test_testing_rig_paths.mojo -- the rig of the daemon's tests where the tests of the daemon do not reach it: the host's paths, a
# package that places files, and the verdict of an update that is not over.
# =============================================================================
#
# The port of `Rig` of crates/hostkeeper-daemon/tests/support/mod.rs (its host paths, its package of units and files, its reading of
# the verdict of an update). The tests of the daemon reach those helpers through hosts and orders; the tests below call each on a
# rig of its own, with what the tests of the daemon never give them (a path below a file, a relative path, a package that places a
# file, an update that is not over), and assert what it answers and what it leaves on disk.
#
# Deviations from the Rust: `there` answers `false` for a path whose lookup fails; `verdict` raises `the update of <service> is not
# finished` while the update is unfinished.
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Verdict
from hostkeeper_steps._sys import chmod, join, mkdir_p, read_text, write_private
from hostkeeper_steps.record import State
from hostkeeper_steps.record_store import RecordStore

from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_rig import PlainRig, plain_unit_text
from hostkeeper_daemon.testing_selfupdate import record_of


def _put_record(rig: PlainRig, service: String, var state: State) raises:
    """Writes the step record of `service` in `state` under the rig's state directory."""
    var dir = join(rig.state, service)
    mkdir_p(dir)
    chmod(dir, 0o700)
    RecordStore(dir).save(record_of(service, state^))


# Proves a path below a file is not there, and a path that is there is: the rig's `there` does not raise for a name it cannot look
# up. Catches a rig that stops a test on a path below a file.
def test_a_path_below_a_file_is_not_there() raises:
    var rig = PlainRig.new("rig-there-below-file", NoHook())
    write_private(rig.dir.join("plain"), String("x").as_bytes())
    assert_true(rig.there("/plain"))
    assert_false(rig.there("/plain/inside"))
    assert_false(rig.there("/missing"))


# Proves a host path is below the rig's directory, whether it starts with a slash or not. Catches a relative path that is read from
# the root of the machine.
def test_a_host_path_is_below_the_rig_directory_with_or_without_a_slash() raises:
    var rig = PlainRig.new("rig-host-path", NoHook())
    assert_equal(rig.host_path("/units/web.service"), join(rig.dir.path, "units/web.service"))
    assert_equal(rig.host_path("units/web.service"), join(rig.dir.path, "units/web.service"))


# Proves a package of units and files is made with the units it names under `units/` and the files it places under `files/`, each
# the plain unit text, and sealed. Catches a file the manifest places that the package does not carry.
def test_a_package_that_places_files_carries_them() raises:
    var rig = PlainRig.new("rig-add-units-files", NoHook())
    var units: List[String] = ["web.service"]
    var run: List[String] = ["web.service"]
    var files = List[Tuple[String, String]]()
    files.append((String("web.conf"), String("/opt/web/web.conf")))
    var dir = rig.add_units("web", "1.0.0", units, run, files)
    assert_equal(read_text(join(join(dir, "units"), "web.service")), plain_unit_text())
    assert_equal(read_text(join(join(dir, "files"), "web.conf")), plain_unit_text())
    assert_true(rig.there(join("/packages/web", "1.0.0.seal")), "the version is sealed")


# Proves the verdict of an update is read from its record once it is over, and refused while it is not: an update still pending is
# `the update of web is not finished`. Catches a verdict read from an update that has none.
def test_the_verdict_of_an_update_that_is_not_over_is_refused() raises:
    var rig = PlainRig.new("rig-verdict-unfinished", NoHook())
    _put_record(rig, "web", State.pending())
    var refused = String()
    try:
        _ = rig.verdict("web")
    except e:
        refused = String(e)
    assert_equal(refused, "the update of web is not finished")
    _put_record(rig, "web", State.finished(Verdict.succeeded(False), Optional[String]()))
    assert_true(rig.verdict("web") == Verdict.succeeded(False))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
