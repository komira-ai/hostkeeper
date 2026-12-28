# =============================================================================
# test_parse_update_stanza.mojo -- what the `apt` backend reads of `apt-get update` and
# `apt-cache show`: the signature forms of apt 2.6 and 3.0, and the stanza of one version.
# =============================================================================
#
# The port of the first ten tests of crates/hostkeeper-install/tests/apt_parse.rs (the ones of
# `parse::update` and `parse::stanza`, under their names); test_parse_steps.mojo holds the
# parsers of the other commands, test_parse_version.mojo dpkg's grammars and order, and
# test_repo_outcome.mojo the reasons. `hostkeeper_install.apt_parse` is the Rust `apt::parse`: each
# parser raises a `Failure` (the Rust `Err`) and answers its value; the phrase lists
# (`SIGNATURE`, `BUSY`, ...) are functions that answer a `List[String]`, as Mojo has no constant
# list of strings. A run is `ToolOutput(Optional[Int](code), stdout, stderr, cut)`.
#
# New in the Mojo port: the phrases of `SIGNATURE` and `UNKNOWN` are asserted to be the Rust ones.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.apt_parse import SIGNATURE, UNKNOWN, stanza, update
from hostkeeper_install.repository_backend import Stanza
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_tools import ToolOutput

comptime D12_OTHER_KEY = "Err:1 file:/repo testing InRelease\n  The following signatures couldn't be verified because the public key is not available: NO_PUBKEY 83F81AA1B13893D8\n"
comptime D12_OTHER_KEY_ERR = "W: GPG error: file:/repo testing InRelease: The following signatures couldn't be verified because the public key is not available: NO_PUBKEY 83F81AA1B13893D8\nE: The repository 'file:/repo testing InRelease' is not signed.\n"
comptime D12_TAMPERED = "Err:1 file:/repo testing InRelease\n  The following signatures were invalid: BADSIG 83F81AA1B13893D8 fixture <f@example.com>\n"
comptime EXPIRED_ERR = "E: Release file for file:/repo/dists/testing/InRelease is expired (invalid since 1d 0h 0min 1s). Updates for this repository will not be applied.\n"
comptime UNSIGNED_ERR = "E: The repository 'file:/repo testing Release' is not signed.\n"
comptime D13_OTHER_KEY = "Err:1 file:/repo testing InRelease\n  Sub-process /usr/bin/sqv returned an error code (1), error message is: Missing key 173A9693D96FD1B4ABD3905183F81AA1B13893D8, which is needed to verify signature.\n"
comptime D13_OTHER_KEY_ERR = "W: OpenPGP signature verification failed: file:/repo testing InRelease: Sub-process /usr/bin/sqv returned an error code (1), error message is: Missing key 173A9693D96FD1B4ABD3905183F81AA1B13893D8, which is needed to verify signature.\nE: The repository 'file:/repo testing InRelease' is not signed.\n"
comptime D13_TAMPERED = "Err:1 file:/repo testing InRelease\n  Sub-process /usr/bin/sqv returned an error code (1), error message is: Verifying signature:            Message has been manipulated\n"
comptime NOT_SIGNED = "E: The repository 'file:/repo testing InRelease' is not signed."

comptime HELLO = "Package: hello\nVersion: 1.0.0-1\nArchitecture: all\nSize: 1234\nFilename: pool/main/h/hello/hello_1.0.0-1_all.deb\nSHA256: 5C1C1E3F2A7F28A6E7B0C0A8C2C3E4D5F6A7B8C9D0E1F2A3B4C5D6E7F8091A2B\nDescription: a greeting\n"
comptime HELLO_SHA = "5c1c1e3f2a7f28a6e7b0c0a8c2c3e4d5f6a7b8c9d0e1f2a3b4c5d6e7f8091a2b"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _run(code: Int, stdout: String, stderr: String) -> ToolOutput:
    """An output that exited `code`, with `stdout` and `stderr`."""
    return ToolOutput(Optional[Int](code), _bytes(stdout), _bytes(stderr), False)


def _update_failed(output: ToolOutput) raises -> Failure:
    try:
        update(output)
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _stanza_failed(output: ToolOutput, package: String, version: String) raises -> Failure:
    try:
        _ = stanza(output, package, version, "amd64")
    except e:
        return e.copy()
    raise Error("the step did not fail")


def _stanza_of(*blocks: String) -> ToolOutput:
    var text = String()
    for i in range(len(blocks)):
        if i > 0:
            text += "\n"
        text += blocks[i]
    return _run(0, text, "")


def _read(output: ToolOutput) raises -> Optional[Stanza]:
    return stanza(output, "hello", "1.0.0-1", "amd64")


def _want(sha256: String, size: UInt64, filename: Optional[String]) -> Stanza:
    return Stanza(sha256, size, filename.copy())


# Proves an update that exits 0 succeeds. Catches an update that is judged by its text.
def test_update_that_exits_0_succeeds() raises:
    update(_run(0, "Hit:1 file:/repo testing InRelease\nReading package lists...\n", ""))


# Proves each form of a signature failure on apt 2.6 and apt 3.0 (another key, a tampered
# index, an expired one, an unsigned one) is `signature`, quoting the closing `E:` line.
# Catches a signature failure reported as a fetch failure, which a later try would repeat.
def test_update_reads_each_signature_form_as_signature() raises:
    var names = List[String]()
    var outs = List[String]()
    var errs = List[String]()
    var quoted = List[String]()
    names.append("d12 other key")
    outs.append(D12_OTHER_KEY)
    errs.append(D12_OTHER_KEY_ERR)
    quoted.append(NOT_SIGNED)
    names.append("d12 tampered")
    outs.append(D12_TAMPERED)
    errs.append("E: The repository 'file:/repo testing InRelease' is not signed.\n")
    quoted.append(NOT_SIGNED)
    names.append("expired")
    outs.append("")
    errs.append(EXPIRED_ERR)
    quoted.append(
        "E: Release file for file:/repo/dists/testing/InRelease is expired (invalid since 1d 0h 0min 1s). Updates"
        " for this repository will not be applied."
    )
    names.append("unsigned")
    outs.append("")
    errs.append(UNSIGNED_ERR)
    quoted.append("E: The repository 'file:/repo testing Release' is not signed.")
    names.append("d13 other key")
    outs.append(D13_OTHER_KEY)
    errs.append(D13_OTHER_KEY_ERR)
    quoted.append(NOT_SIGNED)
    names.append("d13 tampered")
    outs.append(D13_TAMPERED)
    errs.append("E: The repository 'file:/repo testing InRelease' is not signed.\n")
    quoted.append(NOT_SIGNED)
    for i in range(len(names)):
        var failure = _update_failed(_run(100, outs[i], errs[i]))
        assert_true(failure.reason() == Reason.SIGNATURE, names[i])
        assert_equal(failure.detail(), "apt-get update: " + quoted[i], names[i])


# Proves every phrase of `SIGNATURE`, alone in the output, makes an update a signature failure,
# and the list is the nine of the Rust. Catches a phrase of one release's wording that is lost.
def test_update_reads_every_signature_phrase() raises:
    var phrases = SIGNATURE()
    assert_equal(len(phrases), 9)
    assert_equal(phrases[0], "is not signed")
    assert_equal(phrases[1], "is no longer signed")
    assert_equal(phrases[2], "is expired")
    assert_equal(phrases[3], "has expired")
    assert_equal(phrases[4], "NO_PUBKEY")
    assert_equal(phrases[5], "BADSIG")
    assert_equal(phrases[6], "EXPKEYSIG")
    assert_equal(phrases[7], "REVKEYSIG")
    assert_equal(phrases[8], "Missing key")
    for needle in phrases:
        var out = _run(100, "Err:1 x y z\n  " + needle + "\n", "")
        assert_true(_update_failed(out).reason() == Reason.SIGNATURE, needle)


# Proves an update that failed for another cause (the network, a missing suite, a kill) is
# `fetch_failed`. Catches a network failure reported as the release's fault.
def test_update_reads_an_unreachable_repository_as_fetch_failed() raises:
    var out = "Err:1 https://repo.example.com/debian stable InRelease\n  Could not resolve 'repo.example.com'\n"
    var err = (
        "W: Failed to fetch https://repo.example.com/debian/dists/stable/InRelease  Could not resolve"
        " 'repo.example.com'\nE: Some index files failed to download. They have been ignored, or old ones used"
        " instead.\n"
    )
    var failure = _update_failed(_run(100, out, err))
    assert_true(failure.reason() == Reason.FETCH_FAILED)
    assert_equal(
        failure.detail(),
        "apt-get update: E: Some index files failed to download. They have been ignored, or old ones used instead.",
    )
    var killed = _update_failed(ToolOutput())
    assert_true(killed.reason() == Reason.FETCH_FAILED)
    assert_equal(killed.detail(), "apt-get update: ")


# Proves the stanza whose package, version and architecture match is the one read, among
# stanzas of another version, another architecture and another package, an architecture of
# `all` matches, and an upper-case SHA256 is lowered.
# Catches a stanza of a version the order did not name, which would be installed.
def test_stanza_reads_the_matching_stanza_among_several() raises:
    var other_version = String(HELLO).replace("1.0.0-1", "2.0.0-1").replace("1234", "999")
    var other_arch = String(HELLO).replace("all", "arm64").replace("1234", "888")
    var other_package = String(HELLO).replace("hello", "hello-extra").replace("1234", "777")
    var output = _stanza_of(other_version, other_arch, other_package, HELLO)
    var want = _want(
        HELLO_SHA, 1234, Optional[String]("pool/main/h/hello/hello_1.0.0-1_all.deb")
    )
    var found = _read(output)
    assert_true(Bool(found))
    assert_true(found.value() == want)
    var amd64 = String(HELLO).replace("all", "amd64")
    var second = _read(_stanza_of(other_arch, amd64)).value().copy()
    assert_true(second == _want(HELLO_SHA, 1234, Optional[String]("pool/main/h/hello/hello_1.0.0-1_amd64.deb")))


# Proves a stanza with no `Filename` is read with none, and that its other fields are read.
# Catches a missing filename that is read as an empty one.
def test_stanza_without_a_filename_has_none() raises:
    var bare = String(HELLO).replace("Filename: pool/main/h/hello/hello_1.0.0-1_all.deb\n", "")
    var read = _read(_stanza_of(bare)).value().copy()
    assert_equal(read.size, UInt64(1234))
    assert_false(Bool(read.filename))


# Proves an output with no stanza of that package, version and architecture is `None`, and so
# is an empty one. Catches a near match taken for the stanza asked for.
def test_stanza_without_a_match_is_none() raises:
    var other_version = String(HELLO).replace("1.0.0-1", "2.0.0-1")
    var other_arch = String(HELLO).replace("all", "arm64")
    assert_false(Bool(_read(_stanza_of(other_version))))
    assert_false(Bool(_read(_stanza_of(other_arch))))
    assert_false(Bool(_read(_run(0, "", ""))))
    assert_false(Bool(stanza(_stanza_of(HELLO), "other", "1.0.0-1", "amd64")))


# Proves apt-cache's answers for an unknown package or version (exit 100, each phrase of
# `UNKNOWN`) are `None`, not an error. Catches an unknown package reported as a failure of the
# host, where the order is to be deferred.
def test_stanza_reads_apt_caches_unknown_package_answers_as_none() raises:
    var texts = List[String]()
    texts.append("E: No packages found\n")
    texts.append("E: Unable to locate package hello\n")
    texts.append("E: Can't select versions from package 'hello' as it is purely virtual\n")
    texts.append("E: Can't select candidate version from package hello as it has no candidate\n")
    for text in texts:
        assert_false(Bool(_read(_run(100, "", text))), text)
    var phrases = UNKNOWN()
    assert_equal(len(phrases), 4)
    for needle in phrases:
        assert_false(Bool(_read(_run(100, needle, ""))), needle)


# Proves another exit, a kill and an output cut at its start are `io_error`, quoting the run.
# Catches a cut listing that is searched, which could miss the stanza and defer the order for
# ever.
def test_stanza_reads_another_failure_and_cut_output_as_io_error() raises:
    var output = _run(100, "", "E: The package lists or status file could not be parsed or opened.\n")
    var failure = _stanza_failed(output, "hello", "1.0.0-1")
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_equal(
        failure.detail(), "apt-cache show: E: The package lists or status file could not be parsed or opened."
    )
    assert_true(_stanza_failed(ToolOutput(), "hello", "1.0.0-1").reason() == Reason.IO_ERROR)
    var cut = ToolOutput(Optional[Int](0), _bytes(HELLO), List[UInt8](), True)
    var cut_failure = _stanza_failed(cut, "hello", "1.0.0-1")
    assert_true(cut_failure.reason() == Reason.IO_ERROR)
    assert_equal(cut_failure.detail(), "apt-cache show printed more than is kept")


# Proves a matching stanza with no SHA256, a short one, no Size or a Size that is not a number
# is `manifest_invalid`, naming the package and version.
# Catches a stanza with nothing to check the download against that is let through.
def test_stanza_without_a_sha256_or_a_size_is_manifest_invalid() raises:
    var names = List[String]()
    var texts = List[String]()
    names.append("sha")
    texts.append(String(HELLO).replace("SHA256:", "SHA512:"))
    names.append("short")
    texts.append(String(HELLO).replace("SHA256: 5C1C", "SHA256: 5c1c").replace("091A2B", ""))
    names.append("size")
    texts.append(String(HELLO).replace("Size: 1234\n", ""))
    names.append("number")
    texts.append(String(HELLO).replace("1234", "12x4"))
    for i in range(len(names)):
        var failure = _stanza_failed(_stanza_of(texts[i]), "hello", "1.0.0-1")
        assert_true(failure.reason() == Reason.MANIFEST_INVALID, names[i])
        assert_equal(
            failure.detail(), "the index's stanza of hello 1.0.0-1 has no SHA256 and Size", names[i]
        )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
