# =============================================================================
# test_staged.mojo -- the hook program and the `place` sources against the
# staged tree.
# =============================================================================
#
# The port of crates/hostkeeper-release/tests/manifest/staged.rs: a fake tree
# (`_Tree`, a table of path -> TreeEntry that records every path it is asked, in
# order) answers what each path is. A refusal is asserted by its kind, the part
# or program it names, and its full text, exactly.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.release import Hook, Manifest
from hostkeeper_release.staged import StagedError, StagedTree, TreeEntry, TreeProblem, check_staged
from hostkeeper_testkit.release_manifests import (
    bare_manifest,
    container_manifest,
    hook as hook_of,
    place,
    placed_manifest,
)


struct _Tree(StagedTree, Movable):
    """A tree of the given entries; every other path is missing."""

    var paths: List[String]
    var entries: List[TreeEntry]
    var asked: List[String]

    def __init__(out self):
        self.paths = List[String]()
        self.entries = List[TreeEntry]()
        self.asked = List[String]()

    def add(mut self, path: String, entry: TreeEntry):
        self.paths.append(path)
        self.entries.append(entry)

    def entry(mut self, path: String) -> TreeEntry:
        self.asked.append(path)
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                return self.entries[i]
        return TreeEntry.MISSING


def _kind_of(letter: String) -> TreeEntry:
    if letter == "D":
        return TreeEntry.DIRECTORY
    if letter == "L":
        return TreeEntry.LINK
    if letter == "O":
        return TreeEntry.OTHER
    if letter == "M":
        return TreeEntry.MISSING
    return TreeEntry.FILE


def _tree(spec: String) -> _Tree:
    """A tree from `path=K` pieces joined by `,`, K one of F (file), D, L (link), O (other)."""
    var tree = _Tree()
    if spec == "":
        return tree^
    var pieces = spec.split(",")
    for i in range(len(pieces)):
        var pair = String(pieces[i]).split("=")
        tree.add(String(pair[0]), _kind_of(String(pair[1])))
    return tree^


def _names(spec: String) -> List[String]:
    """The paths of `spec`, joined by `,`."""
    var out = List[String]()
    if spec == "":
        return out^
    var pieces = spec.split(",")
    for i in range(len(pieces)):
        out.append(String(pieces[i]))
    return out^


def _assert_asked(tree: _Tree, spec: String, label: String) raises:
    var want = _names(spec)
    assert_equal(len(tree.asked), len(want), label)
    for i in range(len(want)):
        assert_equal(tree.asked[i], want[i], label + " asked " + String(i))


def _refusal(manifest: Manifest, mut tree: _Tree) raises -> StagedError:
    """The error the tree is refused with; raises when the manifest passes."""
    var caught = Optional[StagedError]()
    try:
        check_staged(manifest, tree)
    except e:
        caught = Optional[StagedError](e)
    if not caught:
        raise Error("the staged tree was taken")
    return caught.take()


def _placed_tree() -> _Tree:
    """A tree holding the placed fixture's program and sources."""
    return _tree(
        "bin=D,bin/web=F,units=D,units/web.service=F,units/web@.service=F,"
        "files=D,files/web.conf=F,files/share=D"
    )


def _with_program(program: String) -> Manifest:
    var manifest = placed_manifest()
    var h = hook_of()
    h.command = List[String]()
    h.command.append(program)
    manifest.hook = Optional[Hook](h^)
    manifest.place.clear()
    return manifest^


# Proves a tree holding the program and every source passes, and that each path
# is asked after each of its leading parts, in order (a shared directory is asked
# again for each path below it).
# Catches a well-staged tree refused, or a path asked before its leading parts.
def test_a_tree_holding_the_program_and_every_source_passes_each_part_asked_in_order() raises:
    var tree = _placed_tree()
    check_staged(placed_manifest(), tree)
    _assert_asked(
        tree,
        "bin,bin/web,units,units/web.service,units,units/web@.service,"
        "files,files/web.conf,files,files/share",
        "placed",
    )


def _program_case(
    program: String,
    entries: String,
    problem_kind: Int,
    part: String,
    said: String,
    asked: String,
) raises:
    var tree = _tree(entries)
    var label = program + " " + said
    var e = _refusal(_with_program(program), tree)
    assert_equal(e.kind, StagedError.HOOK_PROGRAM, label)
    assert_equal(e.program, program, label)
    assert_equal(e.why.kind, problem_kind, label)
    assert_equal(e.why.part, part, label)
    assert_equal(String(e.why), said, label)
    assert_equal(
        String(e),
        'hook.command names the program "' + program + '", which ' + said,
        label,
    )
    _assert_asked(tree, asked, label)


# Proves a hook program is a regular file of the tree reached through no link: a
# link part way, a link itself, a directory, another kind, a missing file or part,
# a file used as a directory, and another kind used as a directory are each
# refused with their problem and full text; the walk stops at the first part that
# is wrong; and a program at the top of the tree passes.
# Catches a hook program reached through a link, a link itself, a directory,
# another kind, or missing from the tree passing; or the walk going on below a
# link or a file.
def test_a_hook_program_is_a_regular_file_of_the_tree_reached_through_no_link() raises:
    _program_case(
        "bin/web", "bin=L", TreeProblem.LINK, "bin", "passes through the link bin", "bin"
    )
    _program_case(
        "bin/web",
        "bin=D,bin/web=L",
        TreeProblem.LINK,
        "bin/web",
        "passes through the link bin/web",
        "bin,bin/web",
    )
    _program_case(
        "bin/web",
        "bin=D,bin/web=D",
        TreeProblem.KIND,
        "",
        "is not a regular file",
        "bin,bin/web",
    )
    _program_case(
        "bin/web",
        "bin=D,bin/web=O",
        TreeProblem.KIND,
        "",
        "is not a regular file",
        "bin,bin/web",
    )
    _program_case(
        "bin/web",
        "bin=D",
        TreeProblem.MISSING,
        "bin/web",
        "is not in the tree: bin/web is missing",
        "bin,bin/web",
    )
    _program_case(
        "bin/web", "", TreeProblem.MISSING, "bin", "is not in the tree: bin is missing", "bin"
    )
    _program_case(
        "bin/web/x",
        "bin=D,bin/web=F",
        TreeProblem.NOT_A_DIRECTORY,
        "bin/web",
        "passes through bin/web, which is not a directory",
        "bin,bin/web",
    )
    _program_case(
        "bin/web",
        "bin=O",
        TreeProblem.NOT_A_DIRECTORY,
        "bin",
        "passes through bin, which is not a directory",
        "bin",
    )
    var top = _tree("web=F")
    check_staged(_with_program("web"), top)
    # The four texts of a refusal, built by the factories.
    var texts = List[String]()
    var problems = List[TreeProblem]()
    problems.append(TreeProblem.link("bin"))
    texts.append('hook.command names the program "bin/web", which passes through the link bin')
    problems.append(TreeProblem.missing("bin"))
    texts.append(
        'hook.command names the program "bin/web", which is not in the tree: bin is missing'
    )
    problems.append(TreeProblem.not_a_directory("bin"))
    texts.append(
        'hook.command names the program "bin/web", which passes through bin, which is not a directory'
    )
    problems.append(TreeProblem.kind_(False))
    texts.append('hook.command names the program "bin/web", which is not a regular file')
    for i in range(len(problems)):
        var staged = StagedError.hook_program("bin/web", problems[i].copy())
        assert_equal(staged.kind, StagedError.HOOK_PROGRAM)
        assert_equal(String(staged), texts[i])


def _places(kind: String, source: String) -> Manifest:
    var manifest = placed_manifest()
    var h = hook_of()
    h.command = List[String]()
    h.boot = Optional[String]()
    manifest.hook = Optional[Hook](h^)
    manifest.place.clear()
    var path = String("/opt/web/x")
    if kind == "unit":
        path = "web.service"
    manifest.place.append(place(kind, source, path))
    return manifest^


# Proves a unit source that is a directory is refused, a file source that is a
# directory is taken, a source through a link is refused, and a file source of
# another kind says it wants a file or a directory, each with its full text.
# Catches a unit source that is a directory passing, a file source that is a
# directory refused, or a source through a link passing.
def test_a_place_source_is_a_file_or_for_a_file_entry_a_directory_reached_through_no_link() raises:
    var tree = _tree("share=D,link=L")
    check_staged(_places("file", "share"), tree)
    var unit_dir = _refusal(_places("unit", "share"), tree)
    assert_equal(unit_dir.kind, StagedError.PLACE_SOURCE)
    assert_equal(unit_dir.entry, "share")
    assert_equal(unit_dir.why.kind, TreeProblem.KIND)
    assert_false(unit_dir.why.directory)
    assert_equal(String(unit_dir), 'the place source "share" is not a regular file')
    var through_link = _refusal(_places("file", "link"), tree)
    assert_equal(through_link.kind, StagedError.PLACE_SOURCE)
    assert_equal(through_link.entry, "link")
    assert_equal(through_link.why.kind, TreeProblem.LINK)
    assert_equal(through_link.why.part, "link")
    assert_equal(String(through_link), 'the place source "link" passes through the link link')
    var other = _tree("fifo=O")
    var err = _refusal(_places("file", "fifo"), other)
    assert_equal(err.kind, StagedError.PLACE_SOURCE)
    assert_equal(err.entry, "fifo")
    assert_equal(err.why.kind, TreeProblem.KIND)
    assert_true(err.why.directory)
    assert_equal(
        String(err), 'the place source "fifo" is not a regular file or a directory'
    )


# Proves a manifest with no hook program asks the tree nothing for one: no hook at
# all, and a hook with no command and no places, each pass and ask nothing.
# Catches a manifest with no hook program asking the tree for one.
def test_a_manifest_with_no_hook_program_asks_the_tree_nothing_for_it() raises:
    var tree = _tree("")
    check_staged(bare_manifest(), tree)
    check_staged(container_manifest(), tree)
    assert_equal(len(tree.asked), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
