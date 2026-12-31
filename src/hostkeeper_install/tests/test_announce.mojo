# =============================================================================
# test_announce.mojo -- which installers a daemon announces, and the host's family read from
# its `os-release`.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/announce.rs, but its `mod native` (the nine tests
# of `repository::announce`: `native`, `capable`, `announced`, `installed_apt`), which belong to
# the repository modules (`hostkeeper_install.repository_announce`) and are ported with them.
# The sixteen others are here under their names. The Rust `announce_with` takes a closure that
# reads a file; the Mojo one takes an `OsReleaseReader` (a trait with `read(path)`), and the
# test's reader notes the paths it was asked for in a `Notes` it shares with the test.
# The hosts' files are written under a scratch root.
#
# New in the Mojo port: a value with a quote in the middle (`ID=ub"untu`), an empty value, a
# line that is only a key and an equals sign, a Windows line end, a file of exactly the bound
# and the `names` of an announcement that holds installers.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import join, mkdir_p, symlink, write_atomic
from hostkeeper_steps.fakes import Notes, scratch

from hostkeeper_install.announce import (
    Announcement,
    Family,
    MAX_OS_RELEASE_BYTES,
    OS_RELEASE_FILES,
    OsHost,
    OsReleaseReader,
    announce,
    announce_with,
    family,
    read_bounded,
)


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "announce_" + name)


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
    """Writes `text` at `file` under `root`, its directories made."""
    var dir = join(root, _parent(file))
    mkdir_p(dir)
    var name = String(file.split("/")[len(file.split("/")) - 1])
    write_atomic(dir, name, text)


def _put(root: String, file: String, text: String) raises:
    _put_bytes(root, file, text.as_bytes())


def _linux(root: String) -> OsHost:
    return OsHost(False, root)


def _is(found: Optional[Family], want: Family) -> Bool:
    return Bool(found) and found.value() == want


def _long_text() -> List[UInt8]:
    """`ID=debian` and then line feeds, `MAX_OS_RELEASE_BYTES` + 1 bytes in all."""
    var out = List[UInt8]()
    out.extend("ID=debian\n".as_bytes())
    while len(out) < Int(MAX_OS_RELEASE_BYTES) + 1:
        out.append(UInt8(10))
    return out^


struct _Found(Copyable, Movable):
    """The announcement of a host, taken apart."""

    var installers: Int
    var family: Optional[Family]

    def __init__(out self, installers: Int, family: Optional[Family]):
        self.installers = installers
        self.family = family


def _of_etc(name: String, text: String) raises -> _Found:
    """The announcement of a Linux host whose `/etc/os-release` is `text`."""
    var dir = _dir(name)
    _put(dir, "etc/os-release", text)
    var announced = announce(_linux(dir))
    return _Found(len(announced.installers), announced.family)


# Proves a host announces no installer from its platform and `os-release` alone, and that the
# default announcement of a daemon whose files were not read has none and no family. Catches an
# installer announced by the family alone, which the daemon adds only when the host has the tools.
def test_no_host_announces_an_installer_before_its_native_one_is_added() raises:
    var found = _of_etc("none", "ID=debian\n")
    assert_equal(found.installers, 0)
    var dir = _dir("none-names")
    var announced = announce(_linux(dir))
    assert_equal(len(announced.names()), 0)
    assert_true(Announcement() == Announcement(List[Installer](), Optional[Family]()))
    assert_equal(len(Announcement().installers), 0)
    assert_false(Bool(Announcement().family))


# Proves every `ID` of the table alone names its family, from the text and from a host's file.
# Catches an ID that is missing from the table or in the wrong family.
def test_an_id_alone_names_its_family() raises:
    var ids = List[String]()
    var deb = List[Bool]()
    for id in ["debian", "ubuntu", "fedora", "rhel", "centos", "amzn", "suse", "opensuse"]:
        ids.append(String(id))
    deb.append(True)
    deb.append(True)
    for _ in range(6):
        deb.append(False)
    for i in range(len(ids)):
        var want = Family.DEB if deb[i] else Family.RPM
        assert_true(_is(family("ID=" + ids[i] + "\n"), want), "ID=" + ids[i])
        var found = _of_etc("id-" + ids[i], "ID=" + ids[i] + "\n")
        assert_equal(found.installers, 0)
        assert_true(_is(found.family, want), "ID=" + ids[i])


# Proves a family named only in `ID_LIKE` is found, the quotes and the order of the tokens as
# `os-release(5)` gives them. Catches an `ID_LIKE` that is not read.
def test_a_family_only_in_id_like_is_found() raises:
    assert_true(_is(family('ID=linuxmint\nID_LIKE="ubuntu debian"\n'), Family.DEB))
    assert_true(_is(family('ID="rocky"\nID_LIKE="rhel centos fedora"\n'), Family.RPM))
    assert_true(_is(family('ID="amzn"\nID_LIKE="centos rhel fedora"\n'), Family.RPM))
    assert_true(_is(family('ID="opensuse-leap"\nID_LIKE="suse opensuse"\n'), Family.RPM))


# Proves a host whose `ID_LIKE` is `arch`, which no family names any longer, has no family and
# no installer. Catches an arch family that is announced.
def test_manjaro_whose_arch_family_no_longer_maps_has_no_family() raises:
    var found = _of_etc("manjaro", "ID=manjaro\nID_LIKE=arch\n")
    assert_equal(found.installers, 0)
    assert_false(Bool(found.family))


# Proves an `ID` that names a family wins over an `ID_LIKE` token of another, whatever the order
# of the lines, and that the first `ID_LIKE` token that names a family wins. Catches a family taken
# from the wrong key or the wrong token.
def test_an_id_of_one_family_wins_over_an_id_like_token_of_another() raises:
    assert_true(_is(family("ID_LIKE=fedora\nID=ubuntu\n"), Family.DEB))
    assert_true(_is(family('ID=fedora\nID_LIKE="debian"\n'), Family.RPM))
    assert_true(_is(family('ID=x\nID_LIKE="arch rhel debian"\n'), Family.RPM))


# Proves a Debian host with `rpm` on disk announces no installer and has the Debian family: the
# family decides, not what is installed. Catches a family guessed from the files of the host.
def test_a_debian_host_with_rpm_on_disk_announces_no_other_installer() raises:
    var dir = _dir("debian-rpm")
    _put(dir, "etc/os-release", "ID=debian\n")
    _put(dir, "usr/bin/rpm", "")
    var announced = announce(_linux(dir))
    assert_equal(len(announced.installers), 0)
    assert_true(_is(announced.family, Family.DEB))


# Proves quoted and unquoted values, in double and single quotes and with a backslash escape in
# double quotes, give the same family, and that a backslash in single quotes is kept as it is,
# so the value names nothing. Catches a value read differently from the shell's reading.
def test_quoted_and_unquoted_values_give_the_same_family() raises:
    var texts = List[String]()
    texts.append("ID=ubuntu\n")
    texts.append('ID="ubuntu"\n')
    texts.append("ID='ubuntu'\n")
    texts.append('ID="ub\\untu"\n')
    texts.append("ID=x\nID_LIKE=debian\n")
    texts.append("ID=x\nID_LIKE='debian'\n")
    for text in texts:
        assert_true(_is(family(text), Family.DEB), text)
    assert_false(Bool(family("ID='ub\\untu'\n")))


# Proves comments, blank lines, other keys and the spaces around a line are passed over. Catches
# a comment or an unknown key that makes the file malformed.
def test_comments_blank_lines_and_other_keys_are_passed_over() raises:
    var text = "# a comment\n\n  \nNAME=\"Debian GNU/Linux\"\nPRETTY_NAME='x'\n  ID=debian  \n"
    assert_true(_is(family(text), Family.DEB))


# Proves `/usr/lib/os-release` is read when `/etc/os-release` is missing, and `/etc/os-release`
# is the one read when it can be. Catches the two files read in the other order.
def test_usr_lib_os_release_is_read_when_etc_os_release_is_missing() raises:
    var dir = _dir("usr-lib")
    _put(dir, "usr/lib/os-release", "ID=fedora\n")
    assert_true(_is(announce(_linux(dir)).family, Family.RPM))
    _put(dir, "etc/os-release", "ID=debian\n")
    assert_true(_is(announce(_linux(dir)).family, Family.DEB))


# Proves an `/etc/os-release` that is a link to `/usr/lib/os-release` is followed. Catches a
# read that refuses a link, which most hosts have there.
def test_an_etc_os_release_that_links_to_usr_lib_is_followed() raises:
    var dir = _dir("etc-link")
    _put(dir, "usr/lib/os-release", "ID=ubuntu\n")
    mkdir_p(join(dir, "etc"))
    symlink("../usr/lib/os-release", join(dir, "etc/os-release"))
    assert_true(_is(announce(_linux(dir)).family, Family.DEB))


# Proves an unknown `ID`, an empty file, a file with neither key and no file at all each give
# no family and no installer. Catches a default family.
def test_an_unknown_id_an_empty_file_and_no_file_give_no_family() raises:
    var unknown = _of_etc("unknown", "ID=plan9\n")
    assert_equal(unknown.installers, 0)
    assert_false(Bool(unknown.family))
    var empty = _of_etc("empty", "")
    assert_false(Bool(empty.family))
    var no_id = _of_etc("no-id", "NAME=x\nID_LIKE=\n")
    assert_false(Bool(no_id.family))
    var announced = announce(_linux(_dir("nofile")))
    assert_equal(len(announced.installers), 0)
    assert_false(Bool(announced.family))


# Proves a file with a malformed line (no equals sign, a quote not closed, a backslash at the
# end of a quote, text after the closing quote) gives no family, from the text and from a host's
# file, though its `ID` names one. Catches a malformed file read as far as its first good line.
def test_a_malformed_line_gives_no_family() raises:
    var texts = List[String]()
    texts.append("ID=debian\nthis line has no equals sign\n")
    texts.append('ID="debian\n')
    texts.append("ID='debian\n")
    texts.append('ID="debian\\\n')
    texts.append('ID="debian"x\n')
    for text in texts:
        assert_false(Bool(family(text)), text)
        var found = _of_etc("malformed", text)
        assert_equal(found.installers, 0)
        assert_false(Bool(found.family), text)


# Proves a file one byte over the bound, and a file that is not UTF-8, are read as nothing, a file
# of exactly the bound is read, and a missing file is nothing. Catches an unbounded read and an
# off-by-one at the bound.
def test_a_file_too_long_or_not_utf8_is_read_as_none() raises:
    var dir = _dir("bounded")
    var long = _long_text()
    _put_bytes(dir, "long", Span(long))
    assert_false(Bool(read_bounded(join(dir, "long"))))
    long.resize(Int(MAX_OS_RELEASE_BYTES), UInt8(10))
    _put_bytes(dir, "long", Span(long))
    assert_true(Bool(read_bounded(join(dir, "long"))))
    var binary = List[UInt8]()
    binary.extend("ID=".as_bytes())
    binary.append(UInt8(0xFF))
    binary.append(UInt8(10))
    _put_bytes(dir, "binary", Span(binary))
    assert_false(Bool(read_bounded(join(dir, "binary"))))
    assert_false(Bool(read_bounded(join(dir, "missing"))))


# Proves an `/etc/os-release` that cannot be read (here, longer than the bound) falls back to
# `/usr/lib/os-release`. Catches a fallback only for a file that is missing.
def test_an_etc_os_release_that_cannot_be_read_falls_back_to_usr_lib() raises:
    var dir = _dir("etc-unreadable")
    _put(dir, "usr/lib/os-release", "ID=fedora\n")
    var long = _long_text()
    _put_bytes(dir, "etc/os-release", Span(long))
    assert_true(_is(announce(_linux(dir)).family, Family.RPM))


struct _Noting(OsReleaseReader, Copyable, Movable):
    """A reader that can read nothing and notes each path it was asked for."""

    var asked: Notes

    def __init__(out self, asked: Notes):
        self.asked = asked.copy()

    def read(self, path: String) -> Optional[String]:
        self.asked.add(path)
        return Optional[String]()


# Proves a Mac announces nothing, has no family and never reads `os-release`, and that the same
# root on Linux asks for both files in order when neither can be read. Catches a Mac that reads a
# Linux host's file, and a Linux host that reads them in the other order.
def test_a_mac_announces_nothing_and_never_reads_os_release() raises:
    var dir = _dir("mac")
    _put(dir, "etc/os-release", "ID=debian\n")
    var asked = Notes()
    var announced = announce_with(OsHost(True, dir), _Noting(asked))
    assert_equal(len(announced.installers), 0)
    assert_false(Bool(announced.family))
    assert_equal(len(asked.lines()), 0)
    _ = announce_with(_linux(dir), _Noting(asked))
    var lines = asked.lines()
    assert_equal(len(lines), 2)
    assert_equal(lines[0], join(dir, "etc/os-release"))
    assert_equal(lines[1], join(dir, "usr/lib/os-release"))
    assert_equal(len(OS_RELEASE_FILES), 2)
    assert_equal(OS_RELEASE_FILES[0], "etc/os-release")
    assert_equal(OS_RELEASE_FILES[1], "usr/lib/os-release")


# Proves each family has its name. Catches a family spelled otherwise, which the heartbeat
# carries.
def test_each_family_has_its_name() raises:
    assert_equal(Family.DEB.as_str(), "deb")
    assert_equal(Family.RPM.as_str(), "rpm")


# New in the Mojo port. Proves a value whose quote is in the middle is not a quoted value (it is
# read as it is and names nothing), an empty value names nothing, a line that is a key and an
# equals sign alone is no malformation, and a Windows line end is read as the end of the line.
# Catches a quote taken from the middle of a value, and a carriage return left in the ID.
def test_odd_values_and_line_ends() raises:
    assert_false(Bool(family('ID=ub"untu\n')))
    assert_false(Bool(family("ID=\n")))
    assert_true(_is(family("NAME=\nID=debian\n"), Family.DEB))
    assert_true(_is(family("ID=debian\r\nNAME=x\r\n"), Family.DEB))


# New in the Mojo port. Proves the names of an announcement are the spellings of its installers in
# the order of the list, and two announcements are equal when their installers and family are.
# Catches names in another order, which the heartbeat would carry.
def test_the_names_of_an_announcement_follow_its_installers() raises:
    var installers = List[Installer]()
    installers.append(Installer.APT)
    installers.append(Installer.MACOS_PKG)
    var announced = Announcement(installers^, Optional[Family](Family.DEB))
    var names = announced.names()
    assert_equal(len(names), 2)
    assert_equal(names[0], "apt")
    assert_equal(names[1], "macos-pkg")
    assert_true(announced == announced.copy())
    assert_true(announced != Announcement())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
