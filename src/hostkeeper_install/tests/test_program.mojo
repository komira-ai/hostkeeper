# =============================================================================
# test_program.mojo -- the hook program of a native package, resolved in the tree as
# the installed system would.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/program_tests.rs (all five tests, under the
# same names). Paths are Strings: `resolve` answers the path relative to the tree ("" for the
# root, the Rust `PathBuf::new()`), and `ProgramError` is one struct with a kind whose text is
# the Rust `Display` word for word.
#
# New in the Mojo port: the text of every error by exact equality (the Rust test asserts
# only the loop's), a link whose target is a plain name of its own directory, a file met in
# the middle of the way (`/usr/bin/file/x`) and a path with `.` in it.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, join, mkdir_p, symlink, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.program import MAX_LINKS, ProgramError, check, resolve


def _tree(name: String) raises -> String:
    """A new empty tree of the test."""
    return scratch(test_tmpdir(), "program_" + name)


def _parts(rel: String) -> List[String]:
    """The names of `rel`."""
    var out = List[String]()
    for piece in rel.split("/"):
        out.append(String(piece))
    return out^


def _parent(rel: String) -> String:
    """The directory part of `rel`: every name but the last."""
    var parts = _parts(rel)
    var out = String()
    for i in range(len(parts) - 1):
        if i > 0:
            out += "/"
        out += parts[i]
    return out^


def _name(rel: String) -> String:
    """The last name of `rel`."""
    var parts = _parts(rel)
    return parts[len(parts) - 1].copy()


def _file(root: String, rel: String, mode: Int) raises:
    """A file `rel` of `root` holding `#!/bin/sh`, at exactly `mode`, its directories made."""
    var dir = join(root, _parent(rel))
    mkdir_p(dir)
    write_atomic(dir, _name(rel), "#!/bin/sh\n".as_bytes())
    chmod(join(root, rel), mode)


def _link(root: String, rel: String, target: String) raises:
    """A link `rel` of `root` to the text `target`, its directories made."""
    mkdir_p(join(root, _parent(rel)))
    symlink(target, join(root, rel))


def _err(root: String, program: String) raises -> ProgramError:
    """The error `check` of `program` fails with; raises when it passes."""
    try:
        _ = check(root, program)
    except e:
        return e.copy()
    raise Error("taken: the check of " + program + " passed")


# Proves a program with no link on its way is its own path, relative to the tree. Catches
# an answer with the tree's own directory or a leading slash.
def test_a_program_with_no_link_on_its_way_is_its_own_path() raises:
    var dir = _tree("plain")
    _file(dir, "usr/bin/tierstore", 0o755)
    assert_equal(check(dir, "/usr/bin/tierstore"), "usr/bin/tierstore")


# Proves a link is followed inside the tree, an absolute target from the tree's root and not
# the host's, a relative one from the link's own directory, and a link on a directory of the
# way with the rest of the path walked after it. Catches a link followed out of the tree.
def test_links_are_followed_inside_the_tree_absolute_and_relative() raises:
    var dir = _tree("links")
    _file(dir, "opt/tierstore/bin/tierstore", 0o755)
    _link(dir, "usr/bin/tierstore", "/opt/tierstore/bin/tierstore")
    _link(dir, "usr/sbin/ts", "../bin/tierstore")
    _link(dir, "usr/lib/tierstore", "/opt/tierstore")
    var real = "opt/tierstore/bin/tierstore"
    assert_equal(check(dir, "/usr/bin/tierstore"), real)
    assert_equal(check(dir, "/usr/sbin/ts"), real)
    assert_equal(check(dir, "/usr/lib/tierstore/bin/tierstore"), real)


# Proves `..` never climbs above the tree's root, in a link's target and in the program
# itself, as in a chroot. Catches a path that leaves the package's tree.
def test_dot_dot_never_climbs_above_the_trees_root() raises:
    var dir = _tree("dotdot")
    _file(dir, "usr/bin/x", 0o755)
    _link(dir, "usr/lib/p/x", "../../../../../../usr/bin/x")
    assert_equal(check(dir, "/usr/lib/p/x"), "usr/bin/x")
    assert_equal(check(dir, "/../../usr/bin/x"), "usr/bin/x")


# Proves each program that is not an executable file of the package is refused with its
# own error naming the program given: a relative path, an absent file, a path through a
# file, a dangling link, two links that loop, a directory, and a file with no execute bit.
# Catches a refusal that names the wrong program or the wrong error, and a loop that is
# followed forever.
def test_each_program_that_is_not_an_executable_file_of_the_package_is_refused_by_name() raises:
    var dir = _tree("refused")
    _file(dir, "usr/bin/plain", 0o644)
    mkdir_p(join(dir, "usr/lib/dir"))
    _file(dir, "usr/bin/file", 0o755)
    _link(dir, "usr/bin/dangling", "/nowhere/at/all")
    _link(dir, "usr/bin/a", "b")
    _link(dir, "usr/bin/b", "a")
    assert_true(_err(dir, "usr/bin/file") == ProgramError.not_absolute("usr/bin/file"))
    assert_true(_err(dir, "/usr/bin/absent") == ProgramError.missing("/usr/bin/absent"))
    assert_true(_err(dir, "/usr/bin/file/x") == ProgramError.missing("/usr/bin/file/x"))
    assert_true(_err(dir, "/usr/bin/dangling") == ProgramError.missing("/usr/bin/dangling"))
    assert_true(_err(dir, "/usr/bin/a") == ProgramError.loop("/usr/bin/a"))
    assert_true(_err(dir, "/usr/lib/dir") == ProgramError.not_file("/usr/lib/dir"))
    assert_true(_err(dir, "/usr/bin/plain") == ProgramError.not_executable("/usr/bin/plain"))
    assert_equal(
        String(ProgramError.loop("/usr/bin/a")),
        "/usr/bin/a passes through more than " + String(MAX_LINKS) + " links in the package",
    )


# Proves `resolve` alone answers a directory and the root without the rule of a hook
# program: a directory is its path, `/` is the empty path. Catches `resolve` applying the
# file rule, or the root answered as something else.
def test_resolve_alone_answers_a_directory_and_the_root() raises:
    var dir = _tree("resolve")
    mkdir_p(join(dir, "usr/lib/dir"))
    assert_equal(resolve(dir, "/usr/lib/dir"), "usr/lib/dir")
    assert_equal(resolve(dir, "/"), "")


# New in the Mojo port. Proves the text of every error is the Rust text word for word, with
# the program as given, and MAX_LINKS is 40 as Linux's MAXSYMLINKS. Catches a respelled
# message, which a step record would report.
def test_every_error_says_what_is_wrong_with_the_program() raises:
    assert_equal(MAX_LINKS, 40)
    assert_equal(String(ProgramError.not_absolute("bin/x")), "bin/x is not an absolute path")
    assert_equal(String(ProgramError.missing("/bin/x")), "/bin/x is not a file the package installs")
    assert_equal(String(ProgramError.not_file("/bin/x")), "/bin/x is not a regular file in the package")
    assert_equal(String(ProgramError.not_executable("/bin/x")), "/bin/x is not executable in the package")
    assert_true(ProgramError.missing("/a") != ProgramError.missing("/b"))
    assert_true(ProgramError.missing("/a") != ProgramError.loop("/a"))


# New in the Mojo port. Proves a link to a plain name of its own directory, a `.` in the
# program and in a target, and a chain of links that ends in a file are all resolved to the
# file's real path. Catches a link read from the tree's root instead of its directory, and a
# chain that stops at its first link.
def test_a_plain_target_a_dot_and_a_chain_of_links_are_resolved() raises:
    var dir = _tree("chain")
    _file(dir, "usr/bin/real", 0o755)
    _link(dir, "usr/bin/one", "real")
    _link(dir, "usr/bin/two", "./one")
    _link(dir, "usr/bin/three", "/usr/bin/./two")
    assert_equal(check(dir, "/usr/bin/one"), "usr/bin/real")
    assert_equal(check(dir, "/usr/bin/two"), "usr/bin/real")
    assert_equal(check(dir, "/usr/bin/three"), "usr/bin/real")
    assert_equal(check(dir, "/usr/./bin/real"), "usr/bin/real")


# New in the Mojo port. Proves a chain of exactly MAX_LINKS links is followed and one more
# is the loop error. Catches a limit that is off by one.
def test_the_link_limit_is_the_fortieth_link() raises:
    var dir = _tree("limit")
    _file(dir, "end", 0o755)
    for n in range(MAX_LINKS + 1):
        var target = String("end")
        if n > 0:
            target = "l" + String(n - 1)
        _link(dir, "l" + String(n), target)
    assert_equal(check(dir, "/l" + String(MAX_LINKS - 1)), "end")
    assert_true(_err(dir, "/l" + String(MAX_LINKS)) == ProgramError.loop("/l" + String(MAX_LINKS)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
