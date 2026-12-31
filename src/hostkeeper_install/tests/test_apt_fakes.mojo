# =============================================================================
# test_apt_fakes.mojo -- the scripted apt-get itself (`hostkeeper_install.fakes_apt`), where the
# apt tests do not reach it: how it names a run, what it answers a run it does not know, its
# models of package files, and its read of a `file:` repository on disk.
# =============================================================================
#
# New in the Mojo port (the Rust fake, tests/support/apt_fake.rs and apt_mirror.rs, has no test
# of its own: the apt tests stand on it, and `apt_mirror::read` is used by the daemon's tests,
# which are another step's). These hold the fake to the behaviour the ported tests rely on, so a
# fake that drifts fails here and not in a test about the installer.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join, mkdir_p, write_atomic
from hostkeeper_steps.fakes import Notes, scratch

from hostkeeper_install.fakes_apt import Answer, Deb, FakeHost, Health, label_of
from hostkeeper_install.fakes_env import listing, read, write
from hostkeeper_install.repository_tools import Run, Tool, ToolOutput


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word)
    return out^


def _host(name: String) raises -> FakeHost:
    var dir = scratch(test_tmpdir(), "fakes-" + name)
    return FakeHost(join(dir, "installer.lock"), Notes())


# Proves the fake names each run as the apt tests look a run up: `apt-get` by its verb (update,
# download, install, and install with `--simulate` as simulate), an `apt-get` of no known verb
# as `apt-get ?`, `apt-cache` as `apt-cache show`, `dpkg-query` by its own name, and any other
# tool by its name and its first argument. Catches a label that differs from the one a test
# asks for, so its calls are never found.
def test_the_fake_names_each_run_by_its_verb() raises:
    assert_equal(label_of(Run.offline(Tool.APT_GET, _args("-o", "x", "update"), 1)), "apt-get update")
    assert_equal(label_of(Run.offline(Tool.APT_GET, _args("download", "mdm=1"), 1)), "apt-get download")
    assert_equal(label_of(Run.offline(Tool.APT_GET, _args("install", "mdm=1"), 1)), "apt-get install")
    assert_equal(
        label_of(Run.offline(Tool.APT_GET, _args("install", "--simulate", "mdm=1"), 1)), "apt-get simulate"
    )
    assert_equal(label_of(Run.offline(Tool.APT_GET, _args("moo"), 1)), "apt-get ?")
    assert_equal(label_of(Run.offline(Tool.APT_CACHE, _args("show", "mdm"), 1)), "apt-cache show")
    assert_equal(label_of(Run.offline(Tool.DPKG_QUERY, _args("-W", "mdm"), 1)), "dpkg-query")
    assert_equal(label_of(Run.offline(Tool.DPKG, _args("--purge", "mdm"), 1)), "dpkg --purge")
    assert_equal(label_of(Run.offline(Tool.DPKG_DEB, _args("--field", "x.deb"), 1)), "dpkg-deb --field")
    assert_equal(label_of(Run.offline(Tool.SYSTEMCTL, _args("daemon-reload"), 1)), "systemctl daemon-reload")
    assert_equal(label_of(Run.offline(Tool.APT_MARK, List[String](), 1)), "apt-mark ")


# Proves a run the fake does not know exits 127 with a line saying so, is logged like any other,
# and that an answer given to its label comes first. Catches a fake that answers success to a
# run of a tool nobody scripted.
def test_a_run_the_fake_does_not_know_exits_127() raises:
    var host = _host("unknown")
    var output = host.run(Run.offline(Tool.DPKG, _args("--frobnicate"), 5))
    assert_equal(output.code.value(), 127)
    assert_equal(output.stderr_text(), "the fake does not know dpkg --frobnicate\n")
    assert_equal(len(host.calls()), 1)
    host.answer("dpkg --frobnicate", 0, Answer.output(ToolOutput.exit(0, "scripted\n")))
    var scripted = host.run(Run.offline(Tool.DPKG, _args("--frobnicate"), 5))
    assert_equal(scripted.code.value(), 0)
    assert_equal(len(host.calls_of("dpkg --frobnicate")), 2)


# Proves the model of a package file is unique to each build: two models of the same package and
# version are two files with two digests, a copy is the same file, and the builders add a file,
# a link and a member to the model. Catches two models the fake takes for one file, which would
# make the digest checks of the stage meaningless.
def test_a_package_model_is_unique_to_its_build() raises:
    var one = Deb.new("mdm", "1.4.0-1", "amd64")
    var two = Deb.new("mdm", "1.4.0-1", "amd64")
    assert_true(one.pin() != two.pin())
    assert_equal(one.pin().byte_length(), 64)
    assert_equal(one.copy().pin(), one.pin())
    assert_equal(Int(one.size()), len(one.bytes()))
    var built = one.copy().file("usr/bin/mdm", 0o755, "x").link("usr/bin/l", "mdm").dir("srv", 0o700).member("md5sums")
    assert_equal(len(built.paths()), 3)
    assert_equal(built.pin(), one.pin())
    var changed = built.with_package("other").with_version("2").with_arch("all")
    assert_equal(changed.package, "other")
    assert_equal(changed.version, "2")
    assert_equal(changed.arch, "all")
    assert_equal(len(changed.without("srv").paths()), 2)


def _write_index(dir: String, deb: Deb, filename: String) raises:
    """A `file:` repository of one suite `stable` holding `deb`'s stanza."""
    var binary = join(dir, "dists/stable/main/binary-amd64")
    mkdir_p(binary)
    write(join(dir, "dists/stable/InRelease"), "signed\n")
    var stanza = (
        "Package: " + deb.package + "\nVersion: " + deb.version + "\nArchitecture: " + deb.arch
        + "\nSize: " + String(deb.size()) + "\nFilename: " + filename + "\nSHA256: " + deb.pin() + "\n\n"
    )
    write(join(binary, "Packages"), stanza)


# Proves a `file:` repository no test published to is read from its directory as apt reads one:
# the suite's `InRelease`, then the uncompressed `Packages` of each component, and the stanza of a
# package the fake holds a model of (found by its SHA-256) is listed in the lists the update
# writes; a download finds the package only when the file the stanza's `Filename` names is
# there, with the stanza's digest. Catches a mirror read that lists a package nobody put in the
# directory.
def test_a_file_repository_is_read_from_its_directory() raises:
    var host = _host("mirror")
    var base = scratch(test_tmpdir(), "fakes-mirror-dir")
    var package = Deb.new("mdm", "1.4.0-1", "amd64").file("usr/bin/mdm", 0o755, "x")
    host.add_deb(package.copy())
    _write_index(join(base, "repo"), package, "pool/mdm.deb")
    var work = join(base, "work")
    mkdir_p(join(work, "sources"))
    mkdir_p(join(work, "lists/partial"))
    mkdir_p(join(work, "archives"))
    var uri = "file:" + join(base, "repo")
    write(join(work, "sources/main.sources"), "Types: deb\nURIs: " + uri + "\nSuites: stable\n")
    var options = _args("-o", "Dir::Etc::SourceParts=" + join(work, "sources"))
    var update = options.copy()
    update.append("update")
    var updated = host.run(Run.offline(Tool.APT_GET, update^, 5))
    assert_equal(updated.code.value(), 0)
    var lists = listing(join(work, "lists"))
    var indexed = False
    for name in lists:
        if name.endswith("_Packages"):
            indexed = True
            assert_true("Package: mdm" in read(join(work, "lists/" + name)))
    assert_true(indexed, "the update wrote the index")

    var download = options.copy()
    download.append("download")
    download.append("mdm=1.4.0-1")
    var absent = host.run(Run.offline(Tool.APT_GET, download.copy(), 5).in_dir(join(work, "archives")))
    assert_equal(absent.code.value(), 100)
    assert_true("File not found" in absent.stderr_text())

    mkdir_p(join(join(base, "repo"), "pool"))
    write_atomic(join(join(base, "repo"), "pool"), "mdm.deb", Span(package.bytes()))
    var present = host.run(Run.offline(Tool.APT_GET, download^, 5).in_dir(join(work, "archives")))
    assert_equal(present.code.value(), 0)
    var archived = listing(join(work, "archives"))
    assert_equal(len(archived), 1)
    assert_equal(archived[0], package.file_name())


# Proves a `file:` directory with no suite that has an `InRelease` is no repository: the update
# of its entry fails as an unreachable one does, and a health set on a URI no one published to
# changes nothing. Catches a directory that is read as an empty, signed repository.
def test_a_directory_with_no_release_is_no_repository() raises:
    var host = _host("no-release")
    var base = scratch(test_tmpdir(), "fakes-no-release")
    var work = join(base, "work")
    mkdir_p(join(work, "sources"))
    mkdir_p(join(work, "lists/partial"))
    mkdir_p(join(base, "repo/dists/stable"))
    write(join(work, "sources/main.sources"), "URIs: file:" + join(base, "repo") + "\n")
    host.set_health("file:" + join(base, "repo"), Health.unreachable())
    var update = _args("-o", "Dir::Etc::SourceParts=" + join(work, "sources"), "update")
    var failed = host.run(Run.offline(Tool.APT_GET, update^, 5))
    assert_equal(failed.code.value(), 100)
    assert_true("Could not resolve host" in failed.stderr_text())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
