# =============================================================================
# test_apt_tree.mojo -- the package's files, its units, its hook program and its maintainer
# scripts at `stage` (packages-native.md section 10.2): the one rule on the files is that the hook
# program the manifest names is an executable regular file of the package.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/tree.rs (all eleven tests, under the same
# names). `stage_with(name, service, package, run, hook)` of the Rust file is `_stage_with`: it
# publishes `package`, makes the order of `service` with `run` and the hook program `hook`, and
# stages it; its answer is the `Env` and the `StageResult` (`ok()`, `refusal()`, `dir`).
# `enable.unlinked` is `hostkeeper_install.repository_enable.unlinked`.
#
# New in the Mojo port: the whole text of the refusal of a hook program, of each of the four kinds.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join

from hostkeeper_install.fakes_apt import Deb
from hostkeeper_install.fakes_env import (
    PACKAGE,
    RUN1,
    UNIT_DIR,
    URI,
    V1,
    V2,
    Env,
    StageResult,
    assert_failure,
    deb,
    exists,
    is_dir,
    link_target,
    mode_of,
    order_of,
    unit,
)
from hostkeeper_install.repository_enable import unlinked
from hostkeeper_install.repository_outcome import Class, Outcome, Reason


struct _Staged(Movable):
    var env: Env
    var result: StageResult

    def __init__(out self, var env: Env, var result: StageResult):
        self.env = env^
        self.result = result^


def _stage_with(
    name: String, service: String, package: Deb, run: List[String], hook: Optional[String]
) raises -> _Staged:
    """Stages `package` for `service` with the run units `run` and the hook program `hook`."""
    var env = Env(name)
    _ = env.host.publish(URI, package.copy())
    var order = order_of(service, package, run)
    order.hook = hook.copy()
    var result = env.stage(order)
    return _Staged(env^, result^)


def _stage_package(name: String, package: Deb) raises -> _Staged:
    return _stage_with(name, "mdm", package, RUN1(), Optional[String]())


def _stage_hooked(name: String, package: Deb, program: String) raises -> _Staged:
    return _stage_with(name, "mdm", package, RUN1(), Optional[String](program))


def _unit_names(a: String, b: String) -> List[String]:
    var out: List[String] = [a, b]
    return out^


# Proves each maintainer script, preinst, postinst, prerm, postrm, config and triggers, goes on:
# the package stages, no control member is read, and it installs.
# Catches a package refused for a maintainer script, which a package may carry.
def test_each_maintainer_script_stages_and_installs() raises:
    var scripts: List[String] = ["preinst", "postinst", "prerm", "postrm", "config", "triggers"]
    for script in scripts:
        var env = Env("apt-script")
        _ = env.installed(deb(V1).member(script), RUN1())
        assert_false(env.has_run("dpkg-deb --control"), script)
        var found = env.host.installed(PACKAGE).value().copy()
        assert_equal(found.version, V1, script)


# Proves a package may install files anywhere: under `/opt`, `/etc/cron.d`, a drop-in directory
# of a unit, a link in a unit directory, an enablement link, a unit of another name and kind, a
# file in another package's directory and a program outside `usr/bin`.
# Catches a rule on the paths of a package, which a native package is free of.
def test_files_anywhere_stage() raises:
    var wants = String("etc/systemd/system/multi-user.target.wants/mdm.service")
    var unit_dir = String(UNIT_DIR)
    var package = (
        deb(V1)
        .file("opt/mdm/run", 0o755, "x")
        .file("etc/cron.d/mdm", 0o644, "x")
        .file("etc/sudoers.d/mdm", 0o440, "x")
        .file(unit_dir + "/other.service", 0o644, unit(Optional[String]()))
        .file(unit_dir + "/mdm.mount", 0o644, unit(Optional[String]()))
        .file(unit_dir + "/mdm.service.d/x.conf", 0o644, "x")
        .link(unit_dir + "/mdm-link.service", "mdm.service")
        .link(wants, "/usr/lib/systemd/system/mdm.service")
        .file("usr/lib/other/x", 0o644, "x")
    )
    var staged = _stage_package("apt-anywhere", package)
    assert_false(staged.result.ok().hook)
    for path in package.paths():
        assert_true(exists(join(join(staged.result.dir, "tree"), path)), path)
    assert_true(exists(join(staged.result.dir, "apt")))


# Proves hostkeeper's own package stages like any other, scripts and files anywhere included.
# Catches a special case for the service `hostkeeper`.
def test_hostkeepers_own_package_stages_like_any_other() raises:
    var package = (
        Deb.new("hostkeeper", V1, "amd64")
        .file("usr/bin/hostkeeper", 0o755, "x")
        .file("usr/lib/tmpfiles.d/hostkeeper.conf", 0o644, "x")
        .link("etc/issue.d/hostkeeper.issue", "/run/hostkeeper/enrollment.issue")
        .member("preinst")
        .member("postinst")
    )
    var run: List[String] = ["hostkeeper.service"]
    var staged = _stage_with("apt-own", "hostkeeper", package, run, Optional[String]())
    _ = staged.result.ok()


# Proves a run unit with no `[Install]` section stages and activates with no enablement link,
# and `enable.unlinked` lists it, with the run unit that has a link left out.
# Catches a unit with nothing to enable that fails the activate, or is missing from the list
# of the units hostkeeper starts itself.
def test_a_run_unit_with_no_install_section_gets_no_link_and_is_listed() raises:
    var env = Env("apt-no-install")
    var package = deb(V1).file(String(UNIT_DIR) + "/mdm-bare.service", 0o644, unit(Optional[String]()))
    var run = _unit_names("mdm.service", "mdm-bare.service")
    var done = env.installed(package, run)
    var saved = env.records.saved()
    var record = saved[len(saved) - 1].copy()
    assert_equal(len(record.links), 1)
    assert_equal(record.links[0], "/etc/systemd/system/multi-user.target.wants/mdm.service")
    var left = unlinked(join(done.dir, "tree"), run)
    assert_equal(len(left), 1)
    assert_equal(left[0], "mdm-bare.service")


# Proves a run unit with no unit file in the tree stages and activates, gets no link, and
# `enable.unlinked` lists it, in the order of the run list.
# Catches a run unit with no file that fails the stage, or a list out of the run list's order.
def test_a_run_unit_with_no_unit_file_gets_no_link_and_is_listed() raises:
    var env = Env("apt-no-unit-file")
    var run: List[String] = ["mdm-ghost.service", "mdm.service", "mdm-late.service"]
    var done = env.installed(deb(V1), run)
    var saved = env.records.saved()
    assert_equal(len(saved[len(saved) - 1].links), 1)
    var left = unlinked(join(done.dir, "tree"), run)
    assert_equal(len(left), 2)
    assert_equal(left[0], "mdm-ghost.service")
    assert_equal(left[1], "mdm-late.service")


# Proves a `WantedBy` target that is not a unit name yields no link and no refusal: the unit
# stages, activates, is listed by `enable.unlinked`, and a good target beside it still links.
# Catches a target that is not a unit name written as a link, or refused.
def test_a_wanted_by_target_that_is_not_a_unit_name_yields_no_link() raises:
    var env = Env("apt-bad-target")
    var text = String("[Service]\nExecStart=/usr/bin/mdm\n[Install]\nWantedBy=not a name\nWantedBy=bad\n")
    var package = deb(V1).file(String(UNIT_DIR) + "/mdm.service", 0o644, text)
    var done = env.installed(package, RUN1())
    var saved = env.records.saved()
    assert_equal(len(saved[len(saved) - 1].links), 0)
    assert_false(exists(join(env.dirs.root, "etc/systemd/system")))
    var left = unlinked(join(done.dir, "tree"), RUN1())
    assert_equal(len(left), 1)
    assert_equal(left[0], "mdm.service")
    var mixed = String("[Install]\nWantedBy=bad multi-user.target\n")
    var second = deb(V2).file(String(UNIT_DIR) + "/mdm.service", 0o644, mixed)
    var again = env.installed(second, RUN1())
    var all = env.records.saved()
    assert_equal(len(all[len(all) - 1].links), 1)
    assert_equal(len(unlinked(join(again.dir, "tree"), RUN1())), 0)


# Proves the hook program check: a program that is a regular executable file stages with
# `Staged.hook` true; with no command the package stages with it false.
# Catches a hook program that is not found in the tree, or a hook assumed for no command.
def test_a_hook_program_that_is_executable_stages() raises:
    var with_hook = deb(V1).file("usr/bin/mdm-hook", 0o755, "#!/bin/sh\n")
    var hooked = _stage_hooked("apt-hook", with_hook, "/usr/bin/mdm-hook")
    assert_true(hooked.result.ok().hook)
    var plain = _stage_package("apt-no-hook", with_hook)
    assert_false(plain.result.ok().hook)


# Proves a link to an executable file of the package passes, followed inside the tree: an
# absolute target from the tree's root.
# Catches a link followed on the host's own root, where the target is not.
def test_a_hook_program_that_is_a_link_to_an_executable_stages() raises:
    var package = deb(V1).file("opt/mdm/bin/mdm", 0o755, "#!/bin/sh\n").link("usr/bin/mdm-hook", "/opt/mdm/bin/mdm")
    var staged = _stage_hooked("apt-hook-link", package, "/usr/bin/mdm-hook")
    assert_true(staged.result.ok().hook)


def _hook_case(which: Int) -> Deb:
    """The package of case `which` of the refused hook programs: absent (0), not executable (1), a directory (2), a link
    loop (3)."""
    if which == 0:
        return deb(V1)
    if which == 1:
        return deb(V1).file("usr/bin/mdm-hook", 0o644, "x")
    if which == 2:
        return deb(V1).dir("usr/bin/mdm-hook", 0o755)
    return deb(V1).link("usr/bin/mdm-hook", "/usr/bin/mdm-other").link("usr/bin/mdm-other", "/usr/bin/mdm-hook")


# Proves a hook program that is absent, not executable, a directory or in a link loop is
# `manifest_invalid`, release, failed, naming the command and why, and nothing is kept.
# Catches a program that is not an executable file taken for the hook, which every step would
# then fail to run.
def test_a_hook_program_that_is_not_an_executable_file_is_manifest_invalid() raises:
    var program = String("/usr/bin/mdm-hook")
    var whats: List[String] = ["absent", "not executable", "a directory", "a link loop"]
    var whys: List[String] = [
        "is not a file the package installs",
        "is not executable",
        "is not a regular file",
        "more than 40 links",
    ]
    for which in range(4):
        var staged = _stage_hooked("apt-hook-refused", _hook_case(which), program)
        var failure = staged.result.refusal()
        assert_failure(failure, Reason.MANIFEST_INVALID, Class.RELEASE, Outcome.FAILED)
        assert_true(program in failure.detail(), whats[which] + ": " + String(failure))
        assert_true(whys[which] in failure.detail(), whats[which] + ": " + String(failure))
        assert_false(exists(join(staged.result.dir, "apt")), whats[which])
        assert_equal(len(staged.env.records.saved()), 0)
        assert_equal(len(staged.env.host.all_installed()), 0)


# Proves the extracted tree is normalized: a file loses its setuid, setgid, group-write and
# other-write bits and keeps its execute bits, a directory loses its group and other write
# bits, a link is left alone, and the dpkg install still sees the kept package.
# Catches a setuid file of a package kept in a tree the daemon seals and runs from.
def test_the_extracted_tree_loses_setuid_setgid_and_group_and_other_write() raises:
    var package = (
        deb(V1)
        .file("usr/bin/suid", 0o4755, "x")
        .file("usr/bin/sgid", 0o2775, "x")
        .file("usr/share/mdm/open", 0o666, "x")
        .file("usr/share/mdm/plain", 0o640, "x")
        .dir("srv/mdm", 0o777)
        .link("usr/bin/mdm-link", "/usr/bin/suid")
    )
    var staged = _stage_package("apt-normalize", package)
    _ = staged.result.ok()
    var tree = join(staged.result.dir, "tree")
    assert_equal(mode_of(join(tree, "usr/bin/suid")), 0o755)
    assert_equal(mode_of(join(tree, "usr/bin/sgid")), 0o755)
    assert_equal(mode_of(join(tree, "usr/share/mdm/open")), 0o644)
    assert_equal(mode_of(join(tree, "usr/share/mdm/plain")), 0o640)
    assert_equal(mode_of(join(tree, "srv/mdm")), 0o755)
    assert_equal(link_target(join(tree, "usr/bin/mdm-link")).value(), "/usr/bin/suid")


# Proves the tree directory itself is normalized too (dpkg gives it the package's `./` entry,
# here group-writable) and that a fifo of the package is left out of the copy, which the seal
# cannot hold, while the package still stages.
# Catches a stage that accepts a package whose sealed tree every step then refuses.
def test_the_tree_directory_is_normalized_and_a_fifo_is_left_out_of_the_copy() raises:
    var package = deb(V1).dir("", 0o775).fifo("run/mdm/pipe").file("usr/bin/mdm", 0o755, "x")
    var staged = _stage_package("apt-normalize-root", package)
    _ = staged.result.ok()
    var tree = join(staged.result.dir, "tree")
    assert_equal(mode_of(tree), 0o755)
    assert_false(exists(join(tree, "run/mdm/pipe")))
    assert_true(is_dir(join(tree, "run/mdm")))
    assert_equal(mode_of(join(tree, "usr/bin/mdm")), 0o755)


# New in the Mojo port. Proves the refusal of a hook program says what is wrong with it in the
# words of `program.rs` after `the hook program: `, whole, for each of the four kinds. Catches a
# refusal whose words drift from the report an operator reads.
def test_the_refusal_of_a_hook_program_says_what_is_wrong_with_it() raises:
    var program = String("/usr/bin/mdm-hook")
    var wants: List[String] = [
        "the hook program: /usr/bin/mdm-hook is not a file the package installs",
        "the hook program: /usr/bin/mdm-hook is not executable in the package",
        "the hook program: /usr/bin/mdm-hook is not a regular file in the package",
        "the hook program: /usr/bin/mdm-hook passes through more than 40 links in the package",
    ]
    for which in range(4):
        var staged = _stage_hooked("apt-hook-text", _hook_case(which), program)
        var failure = staged.result.refusal()
        assert_equal(String(failure), "manifest_invalid: " + wants[which])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
