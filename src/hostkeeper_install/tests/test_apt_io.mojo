# =============================================================================
# test_apt_io.mojo -- the host's own failures in the apt installer: a tool that cannot run, a
# records port that fails, a work directory that cannot be made, files that cannot be written.
# Each is `io_error`, failed, environment.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/io.rs (all fifteen tests, under the same
# names), on the scripted apt-get of `hostkeeper_install.fakes_apt` and the `Env` of
# `hostkeeper_install.fakes_env`. The Rust tables of cases with a function pointer are the case
# numbers of `_download_case` and the loops below. A tool that "cannot run" is the fake's
# `Answer.error` (the Rust `Err(ToolError)`); an answer is `Answer.output(ToolOutput)`.
#
# `a_seal_that_cannot_be_deleted_is_an_io_error` needs a directory that denies its owner, which
# a process of the superuser is not denied: it says why and ends when the tests run as root, as
# the Rust test would fail there.
#
# New in the Mojo port: the whole text of the failure of a tool that cannot run.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, mkdir_p, remove_tree, symlink

from hostkeeper_install.apt import Apt
from hostkeeper_install.fakes_apt import Answer, Download
from hostkeeper_install.fakes_env import (
    PACKAGE,
    REMOVE_SECS,
    RUN1,
    SERVICE,
    URI,
    V1,
    Env,
    assert_failure,
    deb,
    write,
    service,
)
from hostkeeper_install.repository_config import Repositories, Repository, parse
from hostkeeper_install.repository_lock import InstallerLock
from hostkeeper_install.repository_outcome import Class, Failure, Outcome, Reason
from hostkeeper_install.repository_tools import ToolOutput


def _assert_io(failure: Failure) raises:
    assert_failure(failure, Reason.IO_ERROR, Class.ENVIRONMENT, Outcome.FAILED)


def _gone() -> Answer:
    return Answer.error("gone")


def _exit(code: Int, stdout: String) -> Answer:
    return Answer.output(ToolOutput.exit(code, stdout))


# Proves a tool that cannot be run at all fails the stage with `io_error`, naming the tool,
# whichever of the stage's seven tools it is, and the host is unchanged.
# Catches a missing tool read as an empty answer, or a stage that goes on without it.
def test_a_tool_that_cannot_run_fails_the_stage() raises:
    var labels: List[String] = [
        "apt-get update",
        "dpkg --print-architecture",
        "apt-cache show",
        "apt-get simulate",
        "apt-get download",
        "dpkg-deb --field",
        "dpkg-deb --extract",
    ]
    for label in labels:
        var env = Env("apt-cannot-run")
        var order = env.publish(deb(V1))
        var before = env.snapshot()
        env.host.cannot_run(label)
        var failure = env.stage(order).refusal()
        _assert_io(failure)
        assert_true("could not be run" in failure.detail(), label + ": " + String(failure))
        env.assert_unchanged(before)


# Proves a tool that cannot be run fails the activate and the remove with `io_error` at each
# of their steps.
# Catches a step of the activate or the remove that treats a missing tool as success.
def test_a_tool_that_cannot_run_fails_the_activate_and_the_remove() raises:
    var steps: List[String] = [
        "dpkg-query",
        "apt-get install",
        "dpkg-query",
        "apt-mark hold",
        "systemctl daemon-reload",
    ]
    var skips: List[Int] = [0, 0, 1, 0, 0]
    for i in range(len(steps)):
        var env = Env("apt-activate-cannot-run")
        var planned = env.staged(deb(V1), RUN1())
        env.host.answer(steps[i], skips[i], _gone())
        _assert_io(env.activate_refusal(planned.order, planned.dir))
    var removes: List[String] = ["dpkg-query", "apt-mark unhold", "dpkg --purge", "systemctl daemon-reload"]
    for label in removes:
        var env = Env("apt-remove-cannot-run")
        _ = env.installed(deb(V1), RUN1())
        env.host.cannot_run(label)
        _assert_io(env.remove_refusal(service(SERVICE), REMOVE_SECS))
        assert_true(Bool(env.records.get(SERVICE)), label)
    var env = Env("apt-drift-cannot-run")
    env.host.cannot_run("dpkg-query")
    _assert_io(env.drift_refusal(service(SERVICE), PACKAGE, 5))


# Proves tools that answer in a way the installer cannot use are `io_error` too: an architecture
# that is not a name, an `apt-cache show` that fails otherwise, a dpkg-query that fails
# otherwise, an `apt-mark` that fails otherwise.
# Catches an answer taken for good because it came with an exit code.
def test_an_answer_the_installer_cannot_use_is_an_io_error() raises:
    var env = Env("apt-odd-answers")
    var order = env.publish(deb(V1))
    env.host.answer("dpkg --print-architecture", 0, _exit(0, "AMD 64\n"))
    _assert_io(env.stage(order).refusal())

    var empty = Env("apt-empty-arch")
    var empty_order = empty.publish(deb(V1))
    empty.host.answer("dpkg --print-architecture", 0, _exit(0, ""))
    _assert_io(empty.stage(empty_order).refusal())

    var shown = Env("apt-show-fails")
    var shown_order = shown.publish(deb(V1))
    shown.host.answer("apt-cache show", 0, _exit(1, ""))
    _assert_io(shown.stage(shown_order).refusal())

    var query = Env("apt-query-fails")
    query.host.answer("dpkg-query", 0, _exit(2, ""))
    _assert_io(query.drift_refusal(service(SERVICE), PACKAGE, 5))

    var hold = Env("apt-hold-fails")
    var planned = hold.staged(deb(V1), RUN1())
    hold.host.answer("apt-mark hold", 0, _exit(100, ""))
    _assert_io(hold.activate_refusal(planned.order, planned.dir))


# Proves a package file dpkg-deb cannot read is `manifest_invalid`: the field read and the
# extraction exit non-zero.
# Catches a package nobody can read that is the host's fault, deferred for ever.
def test_a_package_dpkg_deb_cannot_read_is_manifest_invalid() raises:
    var labels: List[String] = ["dpkg-deb --extract", "dpkg-deb --field"]
    for label in labels:
        var env = Env("apt-unreadable-deb")
        var order = env.publish(deb(V1))
        env.host.answer(label, 0, _exit(2, ""))
        var failure = env.stage(order).refusal()
        assert_true(failure.reason() == Reason.MANIFEST_INVALID, label)


def _download_case(which: Int) -> Download:
    if which == 0:
        return Download.NO_FILE
    if which == 1:
        return Download.TWO_FILES
    if which == 2:
        return Download.UNREADABLE
    return Download.NO_ARCHIVES_DIR


# Proves a download that leaves no package file or two is `fetch_failed`, and one that leaves a
# file the daemon cannot read, or no archives directory, is `io_error`.
# Catches a download taken for done on the word of apt, with no file or the wrong one.
def test_a_download_that_leaves_no_usable_file_fails() raises:
    var reasons: List[Reason] = [Reason.FETCH_FAILED, Reason.FETCH_FAILED, Reason.IO_ERROR, Reason.IO_ERROR]
    var said: List[String] = [
        "left 0 package files",
        "left 2 package files",
        "the downloaded package",
        "the archives directory",
    ]
    for which in range(4):
        if which == 2 and geteuid() == 0:
            print("skip: the superuser reads a file of mode 000, so the download is readable")
            continue
        var env = Env("apt-bad-download")
        var order = env.publish(deb(V1))
        env.host.set_download(_download_case(which))
        var failure = env.stage(order).refusal()
        assert_true(failure.reason() == reasons[which], String(which) + ": " + String(failure))
        assert_true(said[which] in failure.detail(), String(which) + ": " + String(failure))


# Proves a records port that fails is `io_error`: the holder at the stage's start (before any
# tool), the load at the activate's start, the first save (before the install) and the remove's
# load and clear.
# Catches a failure of the records port read as "no record", which would install over a package
# another service owns.
def test_a_records_port_that_fails_is_an_io_error() raises:
    var env = Env("apt-records-holder")
    var order = env.publish(deb(V1))
    env.records.fail_holder(True)
    var failure = env.stage(order).refusal()
    _assert_io(failure)
    assert_true(failure.detail().startswith("the installed record"))
    assert_equal(len(env.host.calls()), 0)

    var load = Env("apt-records-load")
    var planned = load.staged(deb(V1), RUN1())
    load.records.fail_load(True)
    _assert_io(load.activate_refusal(planned.order, planned.dir))
    _assert_io(load.remove_refusal(service(SERVICE), 5))
    _assert_io(load.drift_refusal(service(SERVICE), PACKAGE, 5))

    var save = Env("apt-records-save")
    var to_save = save.staged(deb(V1), RUN1())
    save.records.fail_save(True)
    _assert_io(save.activate_refusal(to_save.order, to_save.dir))
    assert_false(save.has_run("apt-get install"), "nothing installed before the pending record")

    var clear = Env("apt-records-clear")
    _ = clear.installed(deb(V1), RUN1())
    clear.records.fail_clear(True)
    _assert_io(clear.remove_refusal(service(SERVICE), 5))
    assert_false(Bool(clear.host.installed(PACKAGE)), "the purge was done")


# Proves a work directory that cannot be made is `io_error`, in the stage and in the activate.
# Catches a work directory under a file taken for made.
def test_a_work_directory_that_cannot_be_made_is_an_io_error() raises:
    var env = Env("apt-work-file")
    var planned = env.staged(deb(V1), RUN1())
    var blocker = join(env.scratch, "work-is-a-file")
    write(blocker, "x")
    env.dirs.work = blocker
    var failure = env.stage(planned.order).refusal()
    _assert_io(failure)
    assert_true(failure.detail().startswith("the work directory"))
    _assert_io(env.activate_refusal(planned.order, planned.dir))


# Proves an installer lock that cannot be opened is `io_error`, in the stage, the activate and
# the remove, and nothing is installed.
# Catches a lock that fails to open and lets the run go on without it.
def test_an_installer_lock_that_cannot_be_opened_is_an_io_error() raises:
    var env = Env("apt-lock-bad")
    var planned = env.staged(deb(V1), RUN1())
    env.lock = InstallerLock(join(env.scratch, "none/installer.lock"))
    _assert_io(env.stage(planned.order).refusal())
    _assert_io(env.activate_refusal(planned.order, planned.dir))
    _assert_io(env.remove_refusal(service(SERVICE), 5))
    assert_false(Bool(env.records.get(SERVICE)))
    assert_equal(len(env.host.all_installed()), 0)


# Proves a staging directory that is not usable is `io_error`: one that is not there, and one
# whose `apt` is a file; and a work directory that holds a `control` directory already.
# Catches a staging directory that is not checked, and a `control` directory in the work
# directory taken for a package's.
def test_a_staging_directory_that_cannot_be_written_is_an_io_error() raises:
    var env = Env("apt-staging-bad")
    var order = env.publish(deb(V1))
    var missing = join(env.scratch, "nowhere")
    _assert_io(env.stage_into_refusal(order, missing))

    var staging = env.staging()
    write(join(staging, "apt"), "x")
    var failure = env.stage_into_refusal(order, staging)
    _assert_io(failure)
    assert_true("the version's copy of the index" in failure.detail())

    var litter: List[String] = ["control"]
    env.host.set_litter(litter^)
    _ = env.installer().stage(order, env.staging())


# Proves a version directory that is missing is `io_error` at the activate, before anything is
# recorded or installed, and one whose tree lost the run unit activates with no link for it; an
# enablement directory that cannot be made is `io_error`; a service manager that
# cannot reload is `io_error`.
# Catches an activate that records or installs from a version directory it cannot read.
def test_an_activate_over_a_damaged_version_directory_fails() raises:
    var env = Env("apt-activate-damaged")
    var planned = env.staged(deb(V1), RUN1())
    var missing = join(env.scratch, "gone")
    _assert_io(env.activate_refusal(planned.order, missing))
    assert_equal(len(env.records.saved()), 0)

    remove_tree(join(planned.dir, "tree/usr/lib/systemd/system/mdm.service"))
    _ = env.installer().activate(planned.order, planned.dir)
    var saved = env.records.saved()
    assert_equal(len(saved[len(saved) - 1].links), 0)

    var links = Env("apt-activate-links")
    var with_links = links.staged(deb(V1), RUN1())
    mkdir_p(join(links.dirs.root, "etc"))
    write(join(links.dirs.root, "etc/systemd"), "x")
    var failure = links.activate_refusal(with_links.order, with_links.dir)
    _assert_io(failure)
    assert_true("enablement links" in failure.detail())

    var reload = Env("apt-activate-reload")
    var reloading = reload.staged(deb(V1), RUN1())
    reload.host.answer("systemctl daemon-reload", 0, _exit(1, ""))
    _assert_io(reload.activate_refusal(reloading.order, reloading.dir))


# Proves a retire whose directory cannot be inspected is `io_error`.
# Catches a failed look at a version directory read as a directory that is gone.
def test_a_retire_of_a_path_below_a_file_is_an_io_error() raises:
    var env = Env("apt-retire-bad")
    var file = join(env.scratch, "a-file")
    write(file, "x")
    var failure = env.retire_refusal(join(file, "version"))
    _assert_io(failure)
    assert_true(failure.detail().startswith("the version directory"))


# Proves a work directory whose parent is a dangling link, so the directory cannot be made, is
# `io_error` naming the work directory.
# Catches a dangling link taken for a directory that exists.
def test_a_work_directory_below_a_dangling_link_is_an_io_error() raises:
    var env = Env("apt-work-dangling")
    var order = env.publish(deb(V1))
    var dangling = join(env.scratch, "dangling")
    symlink(join(env.scratch, "nowhere/at/all"), dangling)
    env.dirs.work = dangling
    var failure = env.stage(order).refusal()
    _assert_io(failure)
    assert_true(failure.detail().startswith("the work directory"))


# Proves a repository entry whose name cannot be a file name, so the work directory cannot
# take its sources file, is `io_error`, and nothing is fetched.
# Catches an entry named `a/b` that writes its sources file in a directory of its own.
def test_a_sources_file_that_cannot_be_written_is_an_io_error() raises:
    var env = Env("apt-sources-bad")
    var keys = join(env.scratch, "keys")
    var text = (
        "Types: deb\nURIs: " + String(URI) + "\nSuites: stable\nComponents: main\nSigned-By: "
        + join(keys, "main.gpg") + "\n"
    )
    var entries = List[Repository]()
    entries.append(parse("a/b", text, keys))
    env.repositories = Repositories(entries^)
    var order = env.publish(deb(V1))
    order.repository = "a/b"
    var failure = env.stage(order).refusal()
    _assert_io(failure)
    assert_true(failure.detail().startswith("the work directory"))
    assert_equal(len(env.host.calls()), 0)


# Proves the backend's copy of a package file that has no name is `io_error`.
# Catches a copy of `/` that is named by an empty file name.
def test_a_package_file_with_no_name_cannot_be_kept() raises:
    var env = Env("apt-keep-nameless")
    var work = join(env.scratch, "keep-work")
    mkdir_p(join(work, "sources"))
    mkdir_p(join(work, "lists"))
    write(join(work, "sources/main.sources"), "x")
    var meta = join(env.scratch, "keep-meta")
    var said = String()
    try:
        Apt().keep(work, "/", meta, "main")
    except e:
        said = String(e)
    assert_equal(said, "the package file has no name")


# Proves a seal that cannot be deleted (its directory is read-only) is `io_error` naming the
# seal, after the version directory itself was found gone.
# Catches a retire that reports done while the seal of the retired version stays.
def test_a_seal_that_cannot_be_deleted_is_an_io_error() raises:
    if geteuid() == 0:
        print("skip: the superuser may delete a file in a read-only directory")
        return
    var env = Env("apt-retire-seal")
    var parent = join(env.scratch, "sealed")
    mkdir(parent)
    write(join(parent, "v.seal"), "seal")
    chmod(parent, 0o555)
    var failure = env.retire_refusal(join(parent, "v"))
    _assert_io(failure)
    assert_true(failure.detail().startswith("the version's seal"))


# New in the Mojo port. Proves the text of the failure of a tool that cannot run, whole: the
# token, the tool's short name, and the tool's own error. Catches a report that loses the tool's
# reason, which an operator needs to find a missing binary.
def test_the_failure_of_a_tool_that_cannot_run_quotes_its_error() raises:
    var env = Env("apt-cannot-run-text")
    var order = env.publish(deb(V1))
    env.host.answer("dpkg --print-architecture", 0, _gone())
    var failure = env.stage(order).refusal()
    _assert_io(failure)
    assert_equal(String(failure), "io_error: dpkg could not be run: gone")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
