# =============================================================================
# test_apt_verb_edges.mojo -- the verbs of the scripted package manager (`hostkeeper_install.fakes_apt_verbs`) where the apt
# tests do not reach them: a mirror with entries the fake cannot use, the lists it fails to write, a run with nothing to find,
# and a package file it holds no model of.
# =============================================================================
#
# New in the Mojo port (the Rust fake, tests/support/apt_fake.rs, has no test of its own): these hold the fake to the behaviour
# the ported tests rely on, so a fake that drifts fails here and not in a test about the installer.
#
# Deviations from the Rust: none; there is no Rust test to differ from.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join, mkdir_p, write_atomic
from hostkeeper_steps.fakes import Notes, scratch

from hostkeeper_install.fakes_apt import Deb, FakeHost
from hostkeeper_install.fakes_env import write
from hostkeeper_install.repository_tools import Run, Tool


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


def _host(name: String) raises -> FakeHost:
    var dir = scratch(test_tmpdir(), "apt-edges-" + name)
    return FakeHost(join(dir, "installer.lock"), Notes())


def _work(base: String, uri: String) raises -> String:
    """A work directory with its sources entry for `uri`, and lists and archives."""
    var work = join(base, "work")
    mkdir_p(join(work, "sources"))
    mkdir_p(join(work, "lists/partial"))
    mkdir_p(join(work, "archives"))
    write(join(work, "sources/main.sources"), "Types: deb\nURIs: " + uri + "\nSuites: stable\n")
    return work^


def _apt(tool: Tool, work: String, *words: String) -> Run:
    var args = _args("-o", "Dir::Etc::SourceParts=" + join(work, "sources"))
    for word in words:
        args.append(word)
    return Run.offline(tool, args^, 5)


# Proves a mirror whose index holds a stanza with a size that is no number, a stanza of a package the fake has no model of, and
# an entry without a `Filename`, lists only what the fake can serve, and a download of the entry without a `Filename` finds no
# file; a binary directory with no `Packages` is skipped. Catches a mirror read that lists what no model backs.
def test_a_mirror_lists_only_the_entries_the_fake_can_serve() raises:
    var host = _host("mirror")
    var base = scratch(test_tmpdir(), "apt-edges-mirror-dir")
    var package = Deb.new("mdm", "1.4.0-1", "amd64").file("usr/bin/mdm", 0o755, "x")
    host.add_deb(package.copy())
    var binary = join(base, "repo/dists/stable/main/binary-amd64")
    mkdir_p(binary)
    mkdir_p(join(base, "repo/dists/stable/main/binary-arm64"))
    write(join(base, "repo/dists/stable/InRelease"), "signed\n")
    var stanza = "Package: mdm\nVersion: 1.4.0-1\nArchitecture: amd64\nSize: " + String(package.size()) + "\nSHA256: " + package.pin() + "\n"
    write(
        join(binary, "Packages"),
        "Package: mdm\nVersion: 1.4.0-1\nArchitecture: amd64\nSize: lots\nSHA256: " + package.pin() + "\n\n"
        "Package: ghost\nVersion: 1\nArchitecture: amd64\nSize: 1\nSHA256: " + String("0") * 64 + "\n\n" + stanza + "\n",
    )
    var uri = "file:" + join(base, "repo")
    var work = _work(base, uri)
    var updated = host.run(_apt(Tool.APT_GET, work, "update"))
    assert_equal(updated.code.value(), 0)
    var gone = host.run(_apt(Tool.APT_GET, work, "download", "mdm=1.4.0-1").in_dir(join(work, "archives")))
    assert_equal(gone.code.value(), 100)
    assert_true("File not found" in gone.stderr_text())


# Proves an update that cannot write the lists says so and exits 100. Catches an update that reports success with no lists.
def test_an_update_that_cannot_write_the_lists_fails() raises:
    var host = _host("lists")
    var base = scratch(test_tmpdir(), "apt-edges-lists-dir")
    var package = Deb.new("mdm", "1.4.0-1", "amd64")
    var uri = "https://repo.example.test/debian"
    _ = host.publish(uri, package)
    mkdir_p(join(base, "elsewhere/sources"))
    write(join(base, "elsewhere/sources/main.sources"), "URIs: " + uri + "\n")
    var failed = host.run(_apt(Tool.APT_GET, join(base, "elsewhere"), "update"))
    assert_equal(failed.code.value(), 100)
    assert_true("Could not write the lists" in failed.stderr_text())


# Proves `apt-cache show` prints every stanza that matches, a simulate or an install of a version the lists do not hold is not
# found, and an install of one the archive does not hold (an unreadable archive entry, other bytes, or no archive directory) is
# refused. Catches a run that finds what the lists or the archive do not hold.
def test_runs_find_only_what_the_lists_and_the_archive_hold() raises:
    var host = _host("lists-find")
    var base = scratch(test_tmpdir(), "apt-edges-find-dir")
    var work = _work(base, "https://repo.example.test/debian")
    var missing = host.run(_apt(Tool.APT_GET, work, "install", "--simulate", "mdm=1"))
    assert_equal(missing.code.value(), 100)
    var absent = host.run(_apt(Tool.APT_GET, work, "install", "mdm=1"))
    assert_equal(absent.code.value(), 100)
    write(join(work, "lists/x_Packages"), "Package: mdm\nVersion: 1\n\nPackage: mdm\nVersion: 1\nArchitecture: all\n\n")
    var shown = host.run(_apt(Tool.APT_CACHE, work, "show", "mdm=1"))
    assert_equal(shown.code.value(), 0)
    assert_true("Architecture: all" in shown.stdout_text())
    mkdir_p(join(work, "archives/a-directory"))
    write(join(work, "archives/other.deb"), "other bytes")
    host.add_deb(Deb.new("mdm", "2", "amd64"))
    var refused = host.run(_apt(Tool.APT_GET, work, "install", "mdm=1"))
    assert_equal(refused.code.value(), 100)
    assert_true("--no-download" in refused.stderr_text())
    var second = join(base, "second")
    mkdir_p(join(second, "lists"))
    write(join(second, "lists/x_Packages"), "Package: mdm\nVersion: 1\n\n")
    mkdir_p(join(second, "sources"))
    var no_archive = host.run(_apt(Tool.APT_GET, second, "install", "mdm=1"))
    assert_equal(no_archive.code.value(), 100)
    assert_true("--no-download" in no_archive.stderr_text())


# Proves a download of a published package with no directory to put it in finds nothing, and with a directory that is not there
# fails with a line saying it could not write the package. Catches a download that reports a file it did not write.
def test_a_download_with_nowhere_to_write_fails() raises:
    var host = _host("download")
    var base = scratch(test_tmpdir(), "apt-edges-download-dir")
    var uri = "https://repo.example.test/debian"
    _ = host.publish(uri, Deb.new("mdm", "1.4.0-1", "amd64"))
    var work = _work(base, uri)
    var none = host.run(_apt(Tool.APT_GET, work, "download", "mdm=1.4.0-1"))
    assert_equal(none.code.value(), 100)
    var where = host.run(_apt(Tool.APT_GET, work, "download", "mdm=1.4.0-1").in_dir(join(base, "no/such/dir")))
    assert_equal(where.code.value(), 100)
    assert_true("Could not write the package" in where.stderr_text())


# Proves the readers of a package file refuse what the fake holds no model of: too few arguments, a file that is not there, a
# file of other bytes; and an extract into a path below a file fails with the system's reason. Catches a fake that reads fields
# from a file it never made.
def test_a_package_file_without_a_model_is_not_a_debian_archive() raises:
    var host = _host("dpkg-deb")
    var base = scratch(test_tmpdir(), "apt-edges-deb-dir")
    var deb = Deb.new("mdm", "1.4.0-1", "amd64").file("usr/bin/mdm", 0o755, "x")
    host.add_deb(deb.copy())
    write_atomic(base, "model.deb", Span(deb.bytes()))
    write(join(base, "other.deb"), "not a model")
    var few = host.run(Run.offline(Tool.DPKG_DEB, _args("--field"), 5))
    assert_equal(few.code.value(), 2)
    var gone = host.run(Run.offline(Tool.DPKG_DEB, _args("--field", join(base, "gone.deb"), "Package"), 5))
    assert_equal(gone.code.value(), 2)
    var other = host.run(Run.offline(Tool.DPKG_DEB, _args("--field", join(base, "other.deb"), "Package"), 5))
    assert_true("not a Debian format archive" in other.stderr_text())
    var short = host.run(Run.offline(Tool.DPKG_DEB, _args("--extract", join(base, "model.deb")), 5))
    assert_equal(short.code.value(), 2)
    write(join(base, "plain"), "x")
    var below = host.run(Run.offline(Tool.DPKG_DEB, _args("--extract", join(base, "model.deb"), join(base, "plain/x")), 5))
    assert_equal(below.code.value(), 2)
    assert_true(below.stderr_text().startswith("dpkg-deb: error: "), below.stderr_text())


# Proves `systemctl show` finds a unit an installed package's tree holds at the installed version and no other (a package that
# is not installed, or installed at another version, holds none), and `apt-mark` of a package the database lacks is an error.
# Catches a unit found from a package the host does not have.
def test_a_unit_is_found_only_in_the_tree_of_what_is_installed() raises:
    var host = _host("units")
    var unit = Deb.new("mdm", "1.0", "amd64").file("usr/lib/systemd/system/mdm.service", 0o644, "x")
    host.add_deb(unit.copy())
    host.add_deb(Deb.new("mdm", "2.0", "amd64").file("usr/lib/systemd/system/mdm.service", 0o644, "x"))
    host.add_deb(Deb.new("web", "1", "amd64").file("usr/lib/systemd/system/web.service", 0o644, "x"))
    host.set_installed("mdm", "1.0", "i", False)
    var show = _args("show", "--property=LoadState,FragmentPath", "--", "mdm.service")
    var found = host.run(Run.offline(Tool.SYSTEMCTL, show^, 5))
    assert_true("loaded" in found.stdout_text())
    var web = _args("show", "--property=LoadState,FragmentPath", "--", "web.service")
    assert_true("not-found" in host.run(Run.offline(Tool.SYSTEMCTL, web^, 5)).stdout_text())
    var other = _args("show", "--property=LoadState,FragmentPath", "--", "other.service")
    assert_true("not-found" in host.run(Run.offline(Tool.SYSTEMCTL, other^, 5)).stdout_text())
    var marked = host.run(Run.offline(Tool.APT_MARK, _args("hold", "ghost"), 5))
    assert_equal(marked.code.value(), 100)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
