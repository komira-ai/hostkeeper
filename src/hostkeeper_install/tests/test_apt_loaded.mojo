# =============================================================================
# test_apt_loaded.mojo -- the check that systemd loads the package's own unit after a native
# install over an archive version (packages-native.md section 10.6; packages-repositories.md
# section 4.5, `unit_not_loaded`), against the fake's `systemctl show`.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/loaded.rs (all seven tests, under the same
# names). The fake's `systemctl show` reads the unit directory with a link's semantics: a link
# there comes first, and one whose target is gone is no unit. `_Host` is the Rust `Host` of the
# file: a scratch directory, the fake, the unit directory `etc/` the fake watches (as
# `/etc/systemd/system`) and the extracted `tree/`. The Rust table of two ways to put a unit in
# the unit directory (a file, a link) is `_hide(host, 0)` and `_hide(host, 1)`.
#
# New in the Mojo port: `parse_show` of an output with a `LoadState` and no `FragmentPath`.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, mkdir_p, symlink
from hostkeeper_steps.fakes import Notes, scratch

from hostkeeper_install.fakes_apt import Answer, Deb, FakeHost, out
from hostkeeper_install.fakes_env import write
from hostkeeper_install.repository_loaded import SHOW_PROPERTIES, UnitLoad, check_units, parse_show
from hostkeeper_install.repository_outcome import Class, Failure, Outcome, Reason
from hostkeeper_install.repository_tools import Tool

comptime UNIT = "hostkeeper.service"
comptime PACKAGE_UNIT = "usr/lib/systemd/system/hostkeeper.service"
comptime UNIT_DIR = "/etc/systemd/system"
comptime BOUND: UInt64 = 30


struct _Host(Movable):
    """A host whose package `hostkeeper` is installed from a deb holding `PACKAGE_UNIT`, with its extracted tree, and
    whose unit directory the fake reads."""

    var dir: String
    var fake: FakeHost

    def __init__(out self, name: String) raises:
        self.dir = scratch(test_tmpdir(), "loaded-" + name)
        self.fake = FakeHost(join(self.dir, "installer.lock"), Notes())
        var package = Deb.new("hostkeeper", "0.1.246", "amd64").file(PACKAGE_UNIT, 0o644, "[Unit]\n")
        self.fake.add_deb(package^)
        self.fake.set_installed("hostkeeper", "0.1.246", "i", True)
        mkdir_p(join(self.dir, "etc"))
        self.fake.watch_units(join(self.dir, "etc"), UNIT_DIR)
        mkdir_p(join(self.tree(), "usr/lib/systemd/system"))
        write(join(self.tree(), PACKAGE_UNIT), "[Unit]\n")

    def tree(self) -> String:
        return join(self.dir, "tree")

    def at(self, name: String) -> String:
        """The unit directory's entry `name` on disk."""
        return join(join(self.dir, "etc"), name)

    def refusal(self, units: List[String]) raises -> Failure:
        """The failure of the check of `units`; raises when it passes."""
        try:
            check_units(self.fake, self.tree(), units, BOUND)
        except e:
            return e.copy()
        raise Error("taken: the check of the units passed")

    def check(self, units: List[String]) raises:
        check_units(self.fake, self.tree(), units, BOUND)

    def shown(self) raises -> List[String]:
        """The units `systemctl show` was asked about, in order."""
        var units = List[String]()
        for call in self.fake.calls_of("systemctl show"):
            assert_true(call.run.tool == Tool.SYSTEMCTL)
            assert_equal(call.run.bound_secs, BOUND)
            assert_equal(call.run.args[0], "show")
            assert_equal(call.run.args[1], SHOW_PROPERTIES)
            assert_equal(call.run.args[2], "--")
            units.append(call.run.args[3])
        return units^


def _units(a: String) -> List[String]:
    var out: List[String] = [a]
    return out^


def _not_loaded(detail: String) -> Failure:
    return Failure(Reason.UNIT_NOT_LOADED, detail)


def _hide(host: _Host, how: Int) raises:
    """Puts the unit in the unit directory: a file (0) or a link to the package's own unit (1)."""
    if how == 0:
        write(host.at(UNIT), "[Unit]\n")
    else:
        symlink(join(host.tree(), PACKAGE_UNIT), host.at(UNIT))


# Catches an install over an archive version ending well while systemd still finds no unit:
# the dangling link the move left is `unit_not_loaded`, of class environment, a failure.
# Proves a link in the unit directory whose target is gone is refused with the words of the
# report, and that the reason is environment and failed.
def test_a_dangling_link_in_the_unit_directory_is_unit_not_loaded() raises:
    var host = _Host("dangling")
    symlink(
        "/var/lib/hostkeeper/packages/hostkeeper/current/units/hostkeeper.service",
        host.at(UNIT),
    )
    var failure = host.refusal(_units(UNIT))
    assert_true(
        failure
        == _not_loaded(
            "systemd loads hostkeeper.service from no file (LoadState=not-found), not from the "
            "package's unit in /usr/lib/systemd/system/: a unit left in /etc/systemd/system/ "
            "hides it"
        )
    )
    assert_true(failure.reason().class_of() == Class.ENVIRONMENT)
    assert_true(failure.reason().outcome() == Outcome.FAILED)
    assert_equal(failure.reason().token(), "unit_not_loaded")


# Catches a check that only asks whether the unit loads: a file, or a link that resolves, in
# the unit directory loads, but it is not the package's unit.
# Proves both are refused, naming the path systemd loaded the unit from.
def test_a_unit_file_or_live_link_in_the_unit_directory_is_unit_not_loaded() raises:
    var names: List[String] = ["file", "link"]
    for how in range(2):
        var host = _Host(names[how])
        _hide(host, how)
        var failure = host.refusal(_units(UNIT))
        assert_true(
            failure
            == _not_loaded(
                "systemd loads hostkeeper.service from /etc/systemd/system/hostkeeper.service "
                "(LoadState=loaded), not from the package's unit in /usr/lib/systemd/system/: a "
                "unit left in /etc/systemd/system/ hides it"
            ),
            names[how],
        )


# Catches a unit that does not load read as the package's because its file is: a `LoadState`
# other than `loaded` with the package's `FragmentPath` (a unit file systemd refused) is
# `unit_not_loaded`.
# Proves the refusal names the package's unit and the state systemd reported.
def test_the_packages_file_that_does_not_load_is_unit_not_loaded() raises:
    var host = _Host("bad-setting")
    host.fake.answer(
        "systemctl show",
        0,
        Answer.output(
            out(
                0,
                "LoadState=bad-setting\nFragmentPath=/usr/lib/systemd/system/hostkeeper.service\n",
                "",
            )
        ),
    )
    var failure = host.refusal(_units(UNIT))
    assert_true(
        failure
        == _not_loaded(
            "systemd does not load the package's unit "
            "/usr/lib/systemd/system/hostkeeper.service (LoadState=bad-setting)"
        )
    )


# Catches the package's own unit refused: with the unit directory clear, systemd loads it from
# the package's file, from `/usr/lib` or `/lib`.
# Proves both locations pass, and that the unit is the one asked about.
def test_the_packages_unit_loaded_from_its_file_passes() raises:
    var host = _Host("passes")
    host.check(_units(UNIT))
    var shown = host.shown()
    assert_equal(len(shown), 1)
    assert_equal(shown[0], UNIT)

    var lib = _Host("passes-lib")
    var unit = String("hostkeeper-boot.service")
    var rel = "lib/systemd/system/" + unit
    lib.fake.add_file_to_last_deb(rel, 0o644, "[Unit]\n")
    mkdir_p(join(lib.tree(), "lib/systemd/system"))
    write(join(lib.tree(), rel), "[Unit]\n")
    lib.check(_units(unit))


# Catches a unit the package does not install checked, and a template asked about: only the
# archive's units that the package also installs are the package's to answer to.
# Proves a unit with no file in the tree and a template are not asked of systemd.
def test_units_the_package_does_not_install_and_templates_are_not_checked() raises:
    var host = _Host("unchecked")
    var template = String("hello@.service")
    write(join(join(host.tree(), "usr/lib/systemd/system"), template), "[Unit]\n")
    symlink("/gone", host.at("hostkeeper-old.service"))
    var units: List[String] = ["hostkeeper-old.service", template, UNIT]
    host.check(units)
    var shown = host.shown()
    assert_equal(len(shown), 1)
    assert_equal(shown[0], UNIT)


# Catches a failed `systemctl show` read as a verdict on the unit: a command that cannot run,
# or that exits other than 0, is `io_error`, which the daemon tries again.
# Proves both texts, whole.
def test_a_show_that_cannot_run_or_fails_is_io_error() raises:
    var host = _Host("cannot-run")
    host.fake.cannot_run("systemctl show")
    var failure = host.refusal(_units(UNIT))
    assert_true(
        failure
        == Failure(
            Reason.IO_ERROR,
            "systemctl show hostkeeper.service: systemctl show was not found",
        )
    )

    var exits = _Host("exits")
    exits.fake.answer(
        "systemctl show",
        0,
        Answer.output(out(1, "", "Failed to connect to bus\n")),
    )
    var refused = exits.refusal(_units(UNIT))
    assert_true(
        refused
        == Failure(
            Reason.IO_ERROR,
            "systemctl show hostkeeper.service failed: Failed to connect to bus",
        )
    )


# Catches `systemctl show`'s output misread: both properties in either order, a line of
# another property, a line with no `=`, and a value holding `=` are each read as systemd
# prints them.
# Proves the output is read by property name, and that no output is no load state.
def test_show_output_is_read_by_property() raises:
    var read = parse_show("FragmentPath=/usr/lib/a=b.service\nOther=1\nnoise\nLoadState=loaded\n")
    assert_true(read == UnitLoad("loaded", "/usr/lib/a=b.service"))
    assert_true(parse_show("") == UnitLoad())


# New in the Mojo port. Proves a `systemctl show` that answers a `LoadState` and no
# `FragmentPath` is read with an empty path, and that two loads differ by their path.
# Catches a missing property that raises, or an equality that ignores the path.
def test_an_output_with_only_a_load_state_has_an_empty_path() raises:
    var read = parse_show("LoadState=masked\n")
    assert_equal(read.load_state, "masked")
    assert_equal(read.fragment_path, "")
    assert_false(UnitLoad("a", "b") == UnitLoad("a", "c"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
