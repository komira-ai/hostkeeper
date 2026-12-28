# =============================================================================
# test_parse_steps.mojo -- what the `apt` backend reads of the dependency check, the download,
# dpkg-deb, dpkg-query, the install, the hold and the purge.
# =============================================================================
#
# The port of the next twelve tests of crates/hostkeeper-install/tests/apt_parse.rs
# (`simulate_of_the_package_alone_is_ok` to `purge_maps_each_outcome`, and
# `a_tool_stopped_at_its_bound_is_the_hosts_failure`, under their names), over the forms Debian
# 12 (apt 2.6) and Debian 13 (apt 3.0) print. `parse.purge` answers a `Bool` (true: done,
# false: the lock is held, to be tried again); `parse.installed` an `Optional[Installed]`; each
# parser that fails raises a `Failure`. The phrase lists are functions, as in
# test_parse_update_stanza.mojo.
#
# New in the Mojo port: the phrases of `BUSY`, `INTERRUPTED`, `UNMET`, `HASH` and `DEPENDENTS` are
# asserted to be the Rust ones, and a run of the install with no exit code that holds a lock
# phrase is still the stopped run.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.apt_parse import (
    BUSY,
    DEPENDENTS,
    HASH,
    INTERRUPTED,
    UNKNOWN,
    UNMET,
    download,
    fields,
    hold,
    install,
    installed,
    purge,
    simulate,
)
from hostkeeper_install.repository_backend import Fields, Installed
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_tools import ToolOutput

comptime UNMET_OUT = "The following packages have unmet dependencies:\n needsmissing : Depends: nosuchpkg but it is not installable\n"
comptime UNMET_ERR = "E: Unable to correct problems, you have held broken packages.\n"
comptime LOCK_ERR = "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4242 (apt-get)\nE: Unable to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend), is another process using it?\n"
comptime INTERRUPTED_ERR = "E: dpkg was interrupted, you must manually run 'dpkg --configure -a' to correct the problem.\n"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _run(code: Int, stdout: String, stderr: String) -> ToolOutput:
    return ToolOutput(Optional[Int](code), _bytes(stdout), _bytes(stderr), False)


def _cut(code: Int, stdout: String) -> ToolOutput:
    return ToolOutput(Optional[Int](code), _bytes(stdout), List[UInt8](), True)


def _simulate_failed(output: ToolOutput, package: String) raises -> Failure:
    try:
        simulate(output, package)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _download_failed(output: ToolOutput) raises -> Failure:
    try:
        download(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _fields_failed(output: ToolOutput) raises -> Failure:
    try:
        _ = fields(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _installed_failed(output: ToolOutput) raises -> Failure:
    try:
        _ = installed(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _install_failed(output: ToolOutput) raises -> Failure:
    try:
        install(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _hold_failed(output: ToolOutput) raises -> Failure:
    try:
        hold(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _purge_failed(output: ToolOutput) raises -> Failure:
    try:
        _ = purge(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


# Proves a simulation that touches only the package (an install, a configure, a downgrade, with
# or without `:amd64`) is accepted. Catches a package's own lines read as another package's.
def test_simulate_of_the_package_alone_is_ok() raises:
    var texts = List[String]()
    texts.append(
        "Reading package lists...\nInst hello (1.0.0-1 testing [all])\nConf hello (1.0.0-1 testing [all])\n"
    )
    texts.append("Inst hello [2.0.0-1] (1.0.0-1 testing [all])\nConf hello (1.0.0-1 testing [all])\n")
    texts.append("Inst hello:amd64 (1.0.0-1 testing [amd64])\nConf hello:amd64 (1.0.0-1 testing [amd64])\n")
    texts.append("Inst\nInstalling something\nNote: a line\n")
    for text in texts:
        simulate(_run(0, text, ""), "hello")


# Proves a simulation that also installs, configures, removes or purges another package is
# `dependency_changes` naming those packages, without their architecture, in order.
# Catches an install that would also change a package no order named.
def test_simulate_with_another_package_is_dependency_changes() raises:
    var text = (
        "Inst helper (1.0 testing [all])\nInst needsother (1.0 testing [all])\nConf helper (1.0 testing"
        " [all])\nConf needsother (1.0 testing [all])\n"
    )
    var failure = _simulate_failed(_run(0, text, ""), "needsother")
    assert_true(failure.reason() == Reason.DEPENDENCY_CHANGES)
    assert_equal(failure.detail(), "the install of needsother would also change helper")
    var many = "Inst hello (1.0)\nRemv zed:amd64 [1.0]\nPurg zed:amd64 [1.0]\nConf lib:amd64 (2)\nInst helper (1)\n"
    var second = _simulate_failed(_run(0, many, ""), "hello")
    assert_true(second.reason() == Reason.DEPENDENCY_CHANGES)
    assert_equal(second.detail(), "the install of hello would also change helper, lib, zed")


# Proves an unmet dependency (both releases print the same) is `dependency_missing`, each
# phrase of `UNMET` alone is too, and the lock or an interrupted dpkg are read before it.
# Catches the lock or an interrupted dpkg blamed on the release's dependencies.
def test_simulate_reads_unmet_busy_and_interrupted() raises:
    var failure = _simulate_failed(_run(100, UNMET_OUT, UNMET_ERR), "needsmissing")
    assert_true(failure.reason() == Reason.DEPENDENCY_MISSING)
    assert_equal(
        failure.detail(), "the dependency check: E: Unable to correct problems, you have held broken packages."
    )
    var unmet = UNMET()
    assert_equal(len(unmet), 3)
    assert_equal(unmet[0], "unmet dependencies")
    assert_equal(unmet[1], "Unable to correct problems")
    assert_equal(unmet[2], "but it is not installable")
    for needle in unmet:
        assert_true(_simulate_failed(_run(100, needle, ""), "hello").reason() == Reason.DEPENDENCY_MISSING, needle)
    var busy = _simulate_failed(_run(100, "", LOCK_ERR), "hello")
    assert_true(busy.reason() == Reason.PACKAGE_MANAGER_BUSY)
    assert_equal(
        busy.detail(),
        "the dependency check: E: Unable to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend), is"
        " another process using it?",
    )
    assert_true(
        _simulate_failed(_run(100, "", INTERRUPTED_ERR), "hello").reason() == Reason.DPKG_INTERRUPTED
    )
    var both = INTERRUPTED_ERR + LOCK_ERR + UNMET_ERR
    assert_true(_simulate_failed(_run(100, "", both), "hello").reason() == Reason.DPKG_INTERRUPTED)
    var lock_and_unmet = LOCK_ERR + UNMET_ERR
    assert_true(_simulate_failed(_run(100, "", lock_and_unmet), "hello").reason() == Reason.PACKAGE_MANAGER_BUSY)


# Proves a failure with no marker, a kill and a cut listing are `io_error`, not a pass.
# Catches a listing that was cut at its start, so a package that would change is missed, taken
# for a clean check.
def test_simulate_reads_another_failure_and_cut_output_as_io_error() raises:
    var failure = _simulate_failed(_run(100, "", "E: Something else\n"), "hello")
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_equal(failure.detail(), "the dependency check: E: Something else")
    assert_true(_simulate_failed(ToolOutput(), "hello").reason() == Reason.IO_ERROR)
    assert_true(_simulate_failed(_cut(0, "Inst hello (1)\n"), "hello").reason() == Reason.IO_ERROR)


# Proves a download that exits 0 succeeds, each phrase of `HASH` (and the real form) is
# `store_digest_mismatch`, and any other failure or a kill is `fetch_failed`.
# Catches bytes that are not the index's reported as a network failure, which is not retried
# the way a changed repository is.
def test_download_reads_hash_failures_apart_from_fetch_failures() raises:
    download(_run(0, "Get:1 file:/repo hello 1.0.0-1 [1234 B]\n", ""))
    var real = _run(
        100,
        "",
        "E: Failed to fetch file:/repo/pool/hello_1.0.0-1_all.deb  Hash Sum mismatch\n   Hashes of expected file:\n"
        "    - SHA256:5c1c\n   Hashes of received file:\n    - SHA256:aaaa\nE: Failed to fetch some archives.\n",
    )
    var failure = _download_failed(real)
    assert_true(failure.reason() == Reason.STORE_DIGEST_MISMATCH)
    assert_equal(failure.detail(), "apt-get download: E: Failed to fetch some archives.")
    var hash = HASH()
    assert_equal(len(hash), 3)
    assert_equal(hash[0], "Hash Sum mismatch")
    assert_equal(hash[1], "File has unexpected size")
    assert_equal(hash[2], "Hashes of expected file")
    for needle in hash:
        var out = _run(100, "", "E: Failed to fetch x  " + needle + "\n")
        assert_true(_download_failed(out).reason() == Reason.STORE_DIGEST_MISMATCH, needle)
    var other = _run(
        100, "", "E: Failed to fetch https://repo.example.com/x.deb  Could not resolve 'repo.example.com'\n"
    )
    assert_true(_download_failed(other).reason() == Reason.FETCH_FAILED)
    assert_true(_download_failed(ToolOutput()).reason() == Reason.FETCH_FAILED)


# Proves the control fields of a package are read when all three are there, and a missing
# field, or a failed run, is `manifest_invalid`.
# Catches a package whose identity is guessed when a field is missing.
def test_fields_reads_the_three_control_fields_or_fails() raises:
    var read = fields(_run(0, "Package: hello\nVersion: 1.0.0-1\nArchitecture: all\n", ""))
    assert_true(read == Fields("hello", "1.0.0-1", "all"))
    var texts = List[String]()
    texts.append("Package: hello\nVersion: 1.0.0-1\n")
    texts.append("Version: 1.0.0-1\nArchitecture: all\n")
    texts.append("Package: hello\nArchitecture: all\n")
    texts.append("")
    for text in texts:
        assert_true(_fields_failed(_run(0, text, "")).reason() == Reason.MANIFEST_INVALID, text)
    var broken = _run(2, "", "dpkg-deb: error: 'x.deb' is not a Debian format archive\n")
    var failure = _fields_failed(broken)
    assert_true(failure.reason() == Reason.MANIFEST_INVALID)
    assert_equal(
        failure.detail(),
        "the package's control fields cannot be read: dpkg-deb: error: 'x.deb' is not a Debian format archive",
    )
    var all_but_failed = _run(1, "Package: hello\nVersion: 1\nArchitecture: all\n", "")
    assert_true(_fields_failed(all_but_failed).reason() == Reason.MANIFEST_INVALID)


# Proves dpkg-query's status abbreviation decides what is installed: `ii` and `hi` complete,
# `iF` and `iU` installed but not complete, `rc`, `un` and nothing at all not installed.
# Catches a half-configured package taken for an installed one, or a package whose configuration
# files are left taken for one that is there.
def test_installed_reads_the_status_abbreviation() raises:
    assert_true(installed(_run(0, "1.0.0-1\tii \n", "")).value() == Installed("1.0.0-1", True))
    assert_true(installed(_run(0, "1.0.0-1\thi \n", "")).value() == Installed("1.0.0-1", True))
    assert_true(installed(_run(0, "1.0.0-1\tiF \n", "")).value() == Installed("1.0.0-1", False))
    assert_true(installed(_run(0, "1.0.0-1\tiU \n", "")).value() == Installed("1.0.0-1", False))
    assert_false(Bool(installed(_run(0, "1.0.0-1\trc \n", ""))))
    assert_false(Bool(installed(_run(0, "\tun \n", ""))))
    assert_false(Bool(installed(_run(0, "", ""))))
    assert_false(Bool(installed(_run(0, "1.0.0-1\n", ""))))
    assert_true(installed(_run(0, " 1.0.0-1 \tii \n", "")).value() == Installed("1.0.0-1", True))


# Proves dpkg-query's answer for a package it does not know is `None`, and any other failure is
# `io_error`. Catches a missing package reported as a failure of the host.
def test_installed_reads_an_unknown_package_as_none_and_another_failure_as_io_error() raises:
    var unknown = _run(1, "", "dpkg-query: no packages found matching hello\n")
    assert_false(Bool(installed(unknown)))
    for needle in UNKNOWN():
        assert_false(Bool(installed(_run(1, needle, ""))), needle)
    var failure = _installed_failed(_run(2, "", "dpkg-query: error: cannot open the database\n"))
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_equal(failure.detail(), "dpkg-query: dpkg-query: error: cannot open the database")


# Proves an install that exits 0 succeeds; the lock, an interrupted dpkg, an unmet dependency
# and a maintainer script that fails are each their reason, the last `dpkg_error` quoting the
# `E:` line. Catches a host's state blamed on the release (or the release's script on the host).
def test_install_maps_each_failure_to_its_reason() raises:
    install(_run(0, "Setting up hello (1.0.0-1) ...\n", ""))
    var postinst = _run(
        100,
        " installed failing package post-installation script subprocess returned error exit status"
        " 1\nErrors were encountered while processing:\n failing\n",
        "E: Sub-process /usr/bin/dpkg returned an error code (1)\n",
    )
    var failure = _install_failed(postinst)
    assert_true(failure.reason() == Reason.DPKG_ERROR)
    assert_equal(failure.detail(), "apt-get install: E: Sub-process /usr/bin/dpkg returned an error code (1)")
    assert_true(_install_failed(_run(100, "", INTERRUPTED_ERR)).reason() == Reason.DPKG_INTERRUPTED)
    assert_true(_install_failed(_run(100, "", LOCK_ERR)).reason() == Reason.PACKAGE_MANAGER_BUSY)
    assert_true(_install_failed(_run(100, UNMET_OUT, UNMET_ERR)).reason() == Reason.DEPENDENCY_MISSING)
    assert_true(_install_failed(_run(100, "", "")).reason() == Reason.DPKG_ERROR)
    assert_true(
        _install_failed(ToolOutput()).reason() == Reason.IO_ERROR,
        "a run with no exit code was stopped at its bound",
    )


# Proves a hold that exits 0 succeeds, the lock and an interrupted dpkg are their reasons, and
# anything else is `io_error`. Catches a lock held by another process reported as a failed hold.
def test_hold_maps_failures_to_busy_interrupted_or_io_error() raises:
    hold(_run(0, "hello set on hold.\n", ""))
    var busy = BUSY()
    assert_equal(len(busy), 4)
    assert_equal(busy[0], "Could not get lock")
    assert_equal(busy[1], "was locked by another process")
    assert_equal(busy[2], "is locked by another process")
    assert_equal(busy[3], "Unable to acquire the dpkg frontend lock")
    for needle in busy:
        assert_true(_hold_failed(_run(100, "", "E: " + needle + "\n")).reason() == Reason.PACKAGE_MANAGER_BUSY, needle)
    var interrupted = INTERRUPTED()
    assert_equal(len(interrupted), 1)
    assert_equal(interrupted[0], "dpkg was interrupted")
    for needle in interrupted:
        assert_true(_hold_failed(_run(100, needle, "")).reason() == Reason.DPKG_INTERRUPTED, needle)
    var failure = _hold_failed(_run(100, "", "E: Unable to locate package hello\n"))
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_equal(failure.detail(), "apt-mark: E: Unable to locate package hello")


# Proves a purge that exits 0 is done, a held lock is false (to be tried again), an interrupted
# dpkg is `dpkg_interrupted`, a dependent package is `dependency_changes` and any other failure
# is `dpkg_error`. Catches a held lock that fails the removal instead of being waited for.
def test_purge_maps_each_outcome() raises:
    assert_true(purge(_run(0, "Removing hello (1.0.0-1) ...\n", "")))
    for needle in BUSY():
        var out = _run(2, "", "dpkg: error: " + needle + " with pid 1\n")
        assert_false(purge(out), needle)
    var interrupted = _run(
        2, "", "dpkg: error: dpkg was interrupted, you must manually run 'dpkg --configure -a'\n"
    )
    var failure = _purge_failed(interrupted)
    assert_true(failure.reason() == Reason.DPKG_INTERRUPTED)
    assert_equal(
        failure.detail(),
        "dpkg --purge: dpkg: error: dpkg was interrupted, you must manually run 'dpkg --configure -a'",
    )
    var dependents = DEPENDENTS()
    assert_equal(len(dependents), 2)
    assert_equal(dependents[0], "dependency problems")
    assert_equal(dependents[1], "depends on")
    for needle in dependents:
        assert_true(_purge_failed(_run(2, "", "dpkg: " + needle + "\n")).reason() == Reason.DEPENDENCY_CHANGES, needle)
    var other = _run(
        1,
        "",
        "dpkg: error processing package hello (--purge):\n subprocess installed pre-removal script returned error"
        " exit status 1\n",
    )
    var script = _purge_failed(other)
    assert_true(script.reason() == Reason.DPKG_ERROR)
    assert_equal(
        script.detail(), "dpkg --purge: subprocess installed pre-removal script returned error exit status 1"
    )


# Proves a tool stopped at its bound (no exit code) is the host's failure, `io_error`, failed,
# environment, saying it was stopped, for the install and the purge, whatever its output says.
# Catches a timeout blamed on the release as `dpkg_error`, with an empty report.
def test_a_tool_stopped_at_its_bound_is_the_hosts_failure() raises:
    var stopped = ToolOutput(Optional[Int](), _bytes("Unpacking hello (1.0.0-1) ...\n"), List[UInt8](), False)
    var install_failure = _install_failed(stopped)
    assert_true(install_failure.reason() == Reason.IO_ERROR)
    assert_equal(
        install_failure.detail(), "apt-get install was stopped at its bound: Unpacking hello (1.0.0-1) ..."
    )
    var purge_failure = _purge_failed(stopped)
    assert_true(purge_failure.reason() == Reason.IO_ERROR)
    assert_equal(purge_failure.detail(), "dpkg --purge was stopped at its bound: Unpacking hello (1.0.0-1) ...")
    var locked = ToolOutput(Optional[Int](), _bytes(LOCK_ERR), List[UInt8](), False)
    assert_true(_install_failed(locked).reason() == Reason.IO_ERROR, "a stopped run is not a held lock")
    assert_true(_purge_failed(locked).reason() == Reason.IO_ERROR)
    assert_true(Reason.IO_ERROR.class_of().token() == "environment")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
