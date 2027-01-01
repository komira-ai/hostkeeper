# =============================================================================
# test_macos_own.mojo -- hostkeeper's own `.pkg` (packages-native.md section 10.4): its name and entries, and `stage` of it, a
# package like any other, with its script `postinstall` and its job not `Disabled`, whose payload is held to no list.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/own.rs (all its tests, under the same names), and of the `own` module's
# constants and lists, which the Rust tests only through the xtask crate.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName

from hostkeeper_steps.fakes import keeps_mode_bits, scratch

from hostkeeper_install._path import contains
from hostkeeper_install._sys import is_file, join
from hostkeeper_install.fakes_mac import Content, Entry, FakePkg, IDENTIFIER, SERVICE, job_plist
from hostkeeper_install.fakes_mac_rig import Rig
from hostkeeper_install.host import Kind
from hostkeeper_install.macos_own import (
    DIR_MODE,
    GH_PATH,
    NEWSYSLOG_PATH,
    SERVICE as OWN_SERVICE,
    TRUSTED_ROOT_PATH,
    dirs,
    file_modes,
    file_paths,
    identifier,
    is_own,
    list as own_list,
    log_dir,
)
from hostkeeper_install.macos_order import Order
from hostkeeper_install.outcome import Class, Failure, Outcome, Reason
from hostkeeper_install.tools import Tool

comptime WITH_POSTINSTALL = '<scripts><postinstall file="./postinstall"/></scripts>'
comptime BINARY = "/usr/local/bin/hostkeeper"


def _replace(text: String, old: String, new: String) -> String:
    return String(text.replace(old, new))


def own_pkg() raises -> FakePkg:
    """hostkeeper's own package at 1.0: the entries `cargo xtask release macos-pkg` lays out, with the script `postinstall`, as a
    product archive."""
    var pkg = FakePkg.standard(OWN_SERVICE, identifier(), "1.0")
    pkg.payload = List[Entry]()
    for dir in dirs():
        pkg = pkg.put(dir, Content.dir(), 0o755)
    var paths = file_paths()
    var modes = file_modes()
    for i in range(len(paths)):
        var text = paths[i].copy()
        if paths[i].endswith(".plist"):
            text = job_plist(identifier(), "/usr/local/bin/hostkeeper")
        pkg = pkg.put(paths[i], Content.file(text), modes[i])
    pkg.package_info = Optional[String](_replace(pkg.package_info_text(), "<scripts/>", WITH_POSTINSTALL))
    pkg.product = True
    pkg.component_extras = ["Scripts"]
    return pkg^


def _order_for(rig: Rig, service: String, id: String, run: List[String]) raises -> Order:
    var order = rig.order_run("1.0", run)
    order.service = ServiceName.parse(service)
    order.identifier = id.copy()
    return order^


def _refused(what: String, var pkg: FakePkg, service: String, id: String) raises -> Failure:
    """Stages `pkg` as `service` with `id`: the failure it is refused with, the host untouched, and nothing installed."""
    var rig = Rig("own-refused")
    rig.mac.add(pkg^)
    var order = _order_for(rig, service, id, List[String]())
    var tried = rig.try_stage(order, "hostkeeper-1.0")
    if not tried.failure:
        raise Error(what + ": the package was staged")
    var err = tried.failure.value().copy()
    assert_true(err.reason().class_of() == Class.RELEASE, what)
    assert_true(err.reason().outcome() == Outcome.FAILED, what)
    assert_equal(rig.snapshot(), "")
    assert_equal(rig.records.count(), 0)
    assert_equal(len(rig.mac.calls_of(Tool.INSTALLER)), 0)
    assert_equal(len(rig.mac.calls_of(Tool.LAUNCHCTL)), 0)
    return err^


def _staged_own(what: String, var pkg: FakePkg, run: List[String], check_files: Bool = True) raises:
    var rig = Rig("own-staged")
    rig.mac.add(pkg^)
    var order = _order_for(rig, OWN_SERVICE, identifier(), run)
    var tried = rig.try_stage(order, "hostkeeper-1.0")
    if tried.failure:
        raise Error(what + ": " + String(tried.failure.value()))
    for path in file_paths():
        if check_files:
            assert_true(is_file(join(join(tried.staging, "tree"), String(path[byte=1:]))), what + ": " + path)


def _staged_own_at(what: String, var pkg: FakePkg) raises:
    _staged_own(what, pkg^, List[String](), False)


# Proves the package's name is the daemon's launchd label and only the service `hostkeeper` with it is its own. Catches another
# service, or another identifier, taken for hostkeeper's own package.
def test_the_package_is_named_by_the_daemons_label() raises:
    assert_equal(identifier(), "dev.hostkeeper.hostkeeper")
    assert_true(is_own(OWN_SERVICE, identifier()))
    assert_false(is_own("svc", identifier()))
    assert_false(is_own(OWN_SERVICE, "dev.svc.server"))


# Proves the list holds the files with their modes, the log directory and each directory above them, all 0755. Catches a layout
# the release does not lay out, or a directory missing from it.
def test_the_list_is_the_layout_the_release_lays_out() raises:
    var tree = own_list()
    var paths = file_paths()
    var modes = file_modes()
    for i in range(len(paths)):
        var found = tree.get(paths[i])
        assert_true(Bool(found), paths[i])
        assert_true(found.value().kind == Kind.FILE)
        assert_equal(found.value().mode, modes[i])
    assert_equal(paths[0], BINARY)
    assert_equal(paths[2], NEWSYSLOG_PATH)
    assert_equal(paths[3], GH_PATH)
    assert_equal(paths[4], TRUSTED_ROOT_PATH)
    assert_equal(log_dir(), "/private/var/log/hostkeeper")
    var all = dirs()
    assert_true(contains(all, "/usr/local/bin"))
    assert_true(contains(all, "/Library/LaunchDaemons"))
    assert_true(contains(all, "/private/etc/newsyslog.d"))
    assert_true(contains(all, "/usr/local/lib/hostkeeper"))
    assert_true(contains(all, log_dir()))
    assert_true(contains(all, "/private/var/log"))
    for dir in all:
        var found = tree.get(dir)
        assert_true(found.value().kind == Kind.DIR, dir)
        assert_equal(found.value().mode, DIR_MODE)
    assert_equal(len(tree), len(all) + len(paths))


# Proves hostkeeper's own `.pkg`, holding the entries the release lays out and the script `postinstall`, stages: as a product
# archive, as a bare component, and with its job (a `run` label of the order) not `Disabled`. Catches the package refused for
# its script, its job or its layout.
def test_hostkeepers_own_pkg_with_its_entries_and_its_postinstall_stages() raises:
    _staged_own("a product archive", own_pkg(), List[String]())
    var component = own_pkg()
    component.product = False
    _staged_own("a bare component", component^, List[String]())
    var label: List[String] = [identifier()]
    _staged_own("the job run, not Disabled", own_pkg(), label)


# Proves the package has no list of paths: a file beside the binary, a directory a service's rule would not allow, the binary
# with another mode and a directory where the release has a file stage as for any package. Catches a layout rule held against
# hostkeeper's own package.
def test_an_entry_outside_the_release_layout_stages() raises:
    _staged_own_at("a file beside the binary", own_pkg().put("/usr/local/bin/extra", Content.file("x"), 0o755))
    _staged_own_at(
        "a directory above a service's", own_pkg().put("/Library/Application Support", Content.dir(), 0o755)
    )
    _staged_own_at("the binary with another mode", own_pkg().put(BINARY, Content.file("x"), 0o700))
    _staged_own_at("a directory with another mode", own_pkg().put("/usr/local/lib", Content.dir(), 0o700))
    _staged_own_at("a directory where the release has a file", own_pkg().put(BINARY, Content.dir(), 0o755))


# Proves the mode rule of the sealed tree still holds for the package: a setuid binary is manifest_invalid, naming the entry.
# Catches the sealed tree's mode rule waived for hostkeeper's own package.
def test_a_setuid_binary_is_manifest_invalid() raises:
    if not keeps_mode_bits(scratch(test_tmpdir(), "own_setuid_probe"), 0o4755):
        return
    var err = _refused(
        "a setuid binary", own_pkg().put(BINARY, Content.file("x"), 0o4755), OWN_SERVICE, identifier()
    )
    assert_true(err.reason() == Reason.MANIFEST_INVALID)
    assert_equal(
        err.detail(),
        BINARY + " has mode 4755: a setuid, setgid or sticky bit, or writable by group or others",
    )


# Proves every script is allowed: a `preinstall` or `postupgrade` beside the `postinstall` or alone in the component's
# `Scripts`, a `preinstall` or `preupgrade` element in the `PackageInfo`, and a `Scripts` beside the component stage. Catches a
# script of the package refused.
def test_every_script_is_allowed_to_hostkeepers_own_pkg() raises:
    var both: List[String] = ["postinstall", "preinstall"]
    var one = own_pkg()
    one.script_files = both^
    _staged_own_at("a preinstall beside the postinstall", one^)
    var alone = own_pkg()
    alone.script_files = ["postupgrade"]
    _staged_own_at("a postupgrade alone", alone^)
    var names: List[String] = ["preinstall", "preupgrade"]
    for name in names:
        var pkg = own_pkg()
        var both_elements = (
            '<scripts><postinstall file="./postinstall"/><' + name + ' file="./' + name + '"/></scripts>'
        )
        pkg.package_info = Optional[String](_replace(pkg.package_info_text(), WITH_POSTINSTALL, both_elements))
        _staged_own_at("a " + name + " element", pkg^)
    var beside = own_pkg()
    beside.extras = ["Scripts"]
    _staged_own_at("a Scripts beside the component", beside^)


# Proves a Distribution script element is still manifest_invalid for hostkeeper's own package: it decides what installs. Catches
# a `script` of the `Distribution` waived for the own package.
def test_a_distribution_script_element_is_manifest_invalid() raises:
    var pkg = own_pkg()
    pkg.distribution = Optional[String](
        _replace(
            pkg.distribution_text(),
            "</installer-gui-script>",
            "<script>x</script></installer-gui-script>",
        )
    )
    var err = _refused("a Distribution script element", pkg^, OWN_SERVICE, identifier())
    assert_true(err.reason() == Reason.MANIFEST_INVALID)
    assert_equal(err.detail(), "the Distribution has a <script> element")


# Proves the package is no exception and no special case: the same package under another service, and under the service
# `hostkeeper` with another identifier, stages like any other. Catches the own package recognised by anything but its name.
def test_the_package_of_another_service_or_identifier_stages_alike() raises:
    var id = identifier()
    var services: List[String] = [SERVICE, OWN_SERVICE]
    var identifiers: List[String] = [id, IDENTIFIER]
    for i in range(2):
        var pkg = own_pkg()
        pkg.service = services[i].copy()
        pkg.identifier = identifiers[i].copy()
        pkg.package_info = Optional[String](
            _replace(pkg.package_info_text(), 'identifier="' + id + '"', 'identifier="' + identifiers[i] + '"')
        )
        var rig = Rig("own-not-own")
        rig.mac.add(pkg^)
        var order = _order_for(rig, services[i], identifiers[i], List[String]())
        var tried = rig.try_stage(order, "hostkeeper-1.0")
        if tried.failure:
            raise Error(services[i] + ": " + String(tried.failure.value()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
