# =============================================================================
# test_repo_announce.mojo -- when a daemon announces a repository installer: `apt` on a host of
# the `deb` family with the apt tools, an installed apt of 2.2 or later and a repository entry.
# =============================================================================
#
# The port of `mod native` of crates/hostkeeper-install/tests/announce.rs (its twelve tests,
# under their names: the ones of `repository::announce`, here `hostkeeper_install.repository_announce`);
# the rest of that file is in test_announce.mojo. `APT_TOOLS` is a function that answers the six
# tools; `native` and `capable` answer an `Optional[Installer]`; `installed_apt` an
# `Optional[String]`; `announced` takes the installers the build registered as a
# `List[Installer]`. The repositories are `hostkeeper_install.repository_config.Repositories`.
#
# New in the Mojo port: `APT_TOOLS` and `DPKG_STATUS` are asserted to be the Rust paths, and a tool
# that is a link to a file counts as a tool.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join, mkdir_p, symlink, unlink, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.announce import Announcement, Family, OsHost, announce
from hostkeeper_install.repository_announce import (
    APT_FLOOR,
    APT_TOOLS,
    DPKG_STATUS,
    announced,
    capable,
    installed_apt,
    native,
)
from hostkeeper_install.repository_config import Repositories, Repository


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "repo_announce_" + name)


def _parent(file: String) -> String:
    var parts = List[String]()
    for piece in file.split("/"):
        parts.append(String(piece))
    var out = String()
    for i in range(len(parts) - 1):
        if i > 0:
            out += "/"
        out += parts[i]
    return out^


def _put_bytes(root: String, file: String, text: Span[UInt8, _]) raises:
    var dir = join(root, _parent(file))
    mkdir_p(dir)
    var name = String(file.split("/")[len(file.split("/")) - 1])
    write_atomic(dir, name, text)


def _put(root: String, file: String, text: String) raises:
    _put_bytes(root, file, text.as_bytes())


def _one_repository() -> Repositories:
    var components = List[String]()
    components.append("main")
    var entries = List[Repository]()
    entries.append(
        Repository(
            "vendor",
            "https://repo.example.com/debian",
            "stable",
            components^,
            "/etc/hostkeeper/repositories/k.gpg",
            String(),
        )
    )
    return Repositories(entries^)


def _apt_status(version: String) -> String:
    """The dpkg status stanza of an installed apt at `version`."""
    return (
        "Package: dpkg\nStatus: install ok installed\nVersion: 1.21.22\n\n"
        + "Package: apt\nStatus: install ok installed\nPriority: required\nVersion: "
        + version
        + "\n\n"
        + "Package: zlib1g\nStatus: install ok installed\nVersion: 1:1.2.13\n"
    )


def _host(name: String, status: String) raises -> String:
    """A host root with every apt tool and a status file holding `status`."""
    var root = _dir(name)
    for tool in APT_TOOLS():
        _put(root, tool, "")
    _put(root, DPKG_STATUS, status)
    return root^


def _native_of(family: Optional[Family], root: String) raises -> Optional[Installer]:
    return native(family, root, _one_repository())


def _deb() -> Optional[Family]:
    return Optional[Family](Family.DEB)


def _is_apt(found: Optional[Installer]) -> Bool:
    return Bool(found) and found.value() == Installer.APT


def _registered_apt() -> List[Installer]:
    var out = List[Installer]()
    out.append(Installer.APT)
    return out^


# Proves a Debian host with every apt tool, an installed apt of 2.6 and one repository gets
# `apt`, and that the tools are the six of apt and dpkg.
# Catches a host that is not offered the installer it can run, or a tool left out of the six.
def test_a_debian_host_with_the_tools_a_recent_apt_and_a_repository_gets_apt() raises:
    var root = _host("ok", _apt_status("2.6.1"))
    assert_true(_is_apt(_native_of(_deb(), root)))
    var tools = APT_TOOLS()
    assert_equal(len(tools), 6)
    assert_equal(tools[0], "usr/bin/apt-get")
    assert_equal(tools[1], "usr/bin/apt-cache")
    assert_equal(tools[2], "usr/bin/apt-mark")
    assert_equal(tools[3], "usr/bin/dpkg")
    assert_equal(tools[4], "usr/bin/dpkg-deb")
    assert_equal(tools[5], "usr/bin/dpkg-query")
    assert_equal(DPKG_STATUS, "var/lib/dpkg/status")


# Proves any one missing apt tool, taken away alone, leaves the host with no native installer.
# Catches an installer announced on a host that lacks one of the tools its steps run.
def test_a_host_missing_any_one_tool_gets_none() raises:
    for tool in APT_TOOLS():
        var root = _host("tool", _apt_status("2.6.1"))
        unlink(join(root, tool))
        assert_false(Bool(_native_of(_deb(), root)), tool)
    # A directory is not a tool.
    var root = _host("dir", _apt_status("2.6.1"))
    var first = APT_TOOLS()[0]
    unlink(join(root, first))
    mkdir_p(join(root, first))
    assert_false(Bool(_native_of(_deb(), root)))


# Proves the floor is apt 2.2 itself: 2.2 and later are announced, 2.1.18 and an unparseable
# version are not, and an epoch counts.
# Catches a floor that is off by one release, which announces an apt that exits 0 on a failed
# signature check.
def test_the_apt_floor_is_2_2_given() raises:
    assert_equal(APT_FLOOR, "2.2")
    var versions = List[String]()
    var wants = List[Bool]()
    versions.append("2.2")
    wants.append(True)
    versions.append("2.2.4")
    wants.append(True)
    versions.append("2.10.0")
    wants.append(True)
    versions.append("3.0.3")
    wants.append(True)
    versions.append("1:1.0")
    wants.append(True)
    versions.append("2.1.18")
    wants.append(False)
    versions.append("1.8.2-3")
    wants.append(False)
    versions.append("2.2~rc1")
    wants.append(False)
    versions.append("not a version")
    wants.append(False)
    for i in range(len(versions)):
        var root = _host("version", _apt_status(versions[i]))
        assert_equal(_is_apt(_native_of(_deb(), root)), wants[i], versions[i])


# Proves a missing apt stanza, an apt that is not `install ok installed`, an apt stanza with no
# Version, and a missing status file all give none.
# Catches an apt that is taken for installed because its stanza is there.
def test_an_apt_not_installed_or_not_found_gives_none() raises:
    var names = List[String]()
    var statuses = List[String]()
    names.append("none")
    statuses.append("Package: dpkg\nStatus: install ok installed\nVersion: 1.21\n")
    names.append("removed")
    statuses.append("Package: apt\nStatus: deinstall ok config-files\nVersion: 2.6.1\n")
    names.append("half")
    statuses.append("Package: apt\nStatus: install ok half-configured\nVersion: 2.6.1\n")
    names.append("noversion")
    statuses.append("Package: apt\nStatus: install ok installed\n")
    names.append("utils")
    statuses.append("Package: apt-utils\nStatus: install ok installed\nVersion: 2.6.1\n")
    names.append("empty")
    statuses.append("")
    for i in range(len(names)):
        var root = _host(names[i], statuses[i])
        assert_false(Bool(_native_of(_deb(), root)), names[i])
        assert_false(Bool(installed_apt(join(root, DPKG_STATUS))), names[i])
    var root = _host("nostatus", "")
    unlink(join(root, DPKG_STATUS))
    assert_false(Bool(_native_of(_deb(), root)))
    assert_false(Bool(installed_apt(join(root, DPKG_STATUS))))


# Proves another package's installed state or version never leaks into apt's: the version of
# the stanza that names apt, and only that, is the answer.
# Catches a version read from the stanza next to apt's.
def test_the_status_of_another_package_is_not_apts() raises:
    var status = (
        "Package: dpkg\nStatus: install ok installed\nVersion: 9.9\n\n"
        + "Package: apt\nStatus: deinstall ok config-files\nVersion: 8.8\n\n"
        + "Package: apt\nStatus: install ok installed\nVersion: 2.6.1\n\n"
        + "Package: other\nStatus: install ok installed\nVersion: 7.7\n"
    )
    var root = _host("leak", status)
    assert_equal(installed_apt(join(root, DPKG_STATUS)).value(), "2.6.1")


# Proves the status file is read whatever the order of apt's fields and with the last stanza
# unterminated: Version before Status, Status before Package, and no trailing blank line.
# Catches a status read in the order dpkg usually writes it, or one that needs a blank line at
# its end.
def test_the_status_file_is_read_in_any_field_order_and_unterminated() raises:
    var names = List[String]()
    var statuses = List[String]()
    names.append("vfirst")
    statuses.append("Version: 2.6.1\nPackage: apt\nStatus: install ok installed\n")
    names.append("sfirst")
    statuses.append("Status: install ok installed\nVersion: 2.6.1\nPackage: apt\n")
    names.append("blank_end")
    statuses.append("Package: apt\nVersion: 2.6.1\nStatus: install ok installed\n\n")
    names.append("no_newline")
    statuses.append("Package: apt\nVersion: 2.6.1\nStatus: install ok installed")
    for i in range(len(names)):
        var root = _host(names[i], statuses[i])
        assert_equal(installed_apt(join(root, DPKG_STATUS)).value(), "2.6.1", names[i])
        assert_true(_is_apt(_native_of(_deb(), root)), names[i])


# Proves a status file that is not UTF-8 is read as no installed apt, not an error.
# Catches a status file with one odd byte that stops the daemon at its start.
def test_a_status_file_that_is_not_utf8_gives_none() raises:
    var root = _host("binary", "")
    var bytes = List[UInt8]()
    bytes.extend("Package: apt\nStatus: install ok installed\nVersion: ".as_bytes())
    bytes.append(0xFF)
    bytes.append(10)
    _put_bytes(root, DPKG_STATUS, Span(bytes))
    assert_false(Bool(installed_apt(join(root, DPKG_STATUS))))


# Proves a host with no repository entry gets none, whatever else it has.
# Catches an installer announced that has no repository to install from.
def test_a_host_with_no_repository_gets_none() raises:
    var root = _host("norepo", _apt_status("2.6.1"))
    assert_false(Bool(native(_deb(), root, Repositories())))


# Proves `capable` names `apt` for a Debian host with the tools and a recent apt whatever its
# repositories, and none for a host `native` refuses for its family or its tools.
# Catches a `capable` that looks at the repositories, which the daemon has not yet been sent.
def test_a_host_is_capable_of_apt_without_looking_at_its_repositories() raises:
    var root = _host("capable", _apt_status("2.6.1"))
    assert_true(_is_apt(capable(_deb(), root)))
    assert_false(Bool(capable(Optional[Family](Family.RPM), root)))
    var old = _host("capable_old", _apt_status("2.1"))
    assert_false(Bool(capable(_deb(), old)))


# Proves the rpm family and a host with no family get none, even with apt's tools and status.
# Catches an installer announced from what is on disk, not from the family.
def test_the_rpm_family_and_no_family_get_none() raises:
    var root = _host("rpm", _apt_status("2.6.1"))
    assert_false(Bool(_native_of(Optional[Family](Family.RPM), root)))
    assert_false(Bool(_native_of(Optional[Family](), root)))


# Proves a Debian host with `/usr/bin/rpm` on disk still gets `apt` alone: the family decides,
# not what is installed. Catches a second native installer announced beside the host's own.
def test_a_debian_host_with_rpm_present_still_gets_apt_alone() raises:
    var root = _host("rpm_on_disk", _apt_status("2.6.1"))
    _put(root, "etc/os-release", "ID=debian\n")
    _put(root, "usr/bin/rpm", "")
    var found = announce(OsHost(False, root))
    assert_true(found.family.value() == Family.DEB)
    var chosen = native(found.family, root, _one_repository())
    assert_true(_is_apt(chosen))
    var all = announced(found, chosen, _registered_apt())
    assert_equal(len(all.installers), 1)
    assert_true(all.installers[0] == Installer.APT)


# Proves the native installer is added only when the build registered it: with `apt`
# registered it is added; without, nothing is added; `None` adds nothing.
# Catches a coordinator that orders an entry the host would defer.
def test_announced_adds_a_native_installer_only_when_registered() raises:
    var base = Announcement()
    var added = announced(base.copy(), Optional[Installer](Installer.APT), _registered_apt())
    assert_equal(len(added.installers), 1)
    assert_true(added.installers[0] == Installer.APT)
    assert_false(Bool(added.family))
    assert_equal(len(added.names()), 1)
    assert_equal(added.names()[0], "apt")
    var without = announced(base.copy(), Optional[Installer](Installer.APT), List[Installer]())
    assert_true(without == base)
    assert_equal(len(without.installers), 0)
    var none = announced(base.copy(), Optional[Installer](), _registered_apt())
    assert_true(none == base)


# New in the Mojo port. Proves a tool that is a link to a file counts as a tool (the check is
# on what the path leads to), and a link to nothing does not. Catches a tool check that refuses
# the links an alternatives system makes.
def test_a_tool_that_is_a_link_to_a_file_counts() raises:
    var root = _host("tool_link", _apt_status("2.6.1"))
    var first = join(root, APT_TOOLS()[0])
    unlink(first)
    _put(root, "usr/bin/apt-get.real", "")
    symlink(join(root, "usr/bin/apt-get.real"), first)
    assert_true(_is_apt(_native_of(_deb(), root)))
    unlink(join(root, "usr/bin/apt-get.real"))
    assert_false(Bool(_native_of(_deb(), root)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
