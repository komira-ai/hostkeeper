# =============================================================================
# test_version_error.mojo -- why a version directory was not published, and how the step
# record reports it; the modes the version directory keeps.
# =============================================================================
#
# The port of `every_error_has_one_reason_and_says_what_happened` of
# crates/hostkeeper-install/tests/version/formats.rs (the other tests of that file are in
# test_version_formats.mojo and test_version_host_fs.mojo). `UnpackError` is one struct with a
# kind and a static constructor per Rust variant (`no_space`, `artifact_changed`,
# `seal_unreadable`, `seal_schema`, `reserved_version`, `version_too_long`, `io`); its text is
# the Rust `Display` word for word. The Rust `io::Error` is `hostkeeper_steps._sys.IoError`.
#
# New in the Mojo port: `of_io`, the crate-private constructor that makes `NoSpace` of ENOSPC and
# EDQUOT (both numbers asserted), asserted directly; the four modes of the version module; and
# the equality of two errors.
#
# No fixture file is read.
# =============================================================================

from std.sys.info import CompilationTarget
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError

from hostkeeper_install.version import (
    ARCHIVE_VERSION_MODE,
    PACKAGES_MODE,
    SERVICE_MODE,
    VERSION_MODE,
)
from hostkeeper_install.version_error import (
    REASON_ARTIFACT_CHANGED,
    REASON_DAEMON_TOO_OLD,
    REASON_IO_ERROR,
    REASON_NO_SPACE,
    REASON_RESERVED_VERSION,
    REASON_VERSION_TOO_LONG,
    UnpackError,
)

comptime EDQUOT = 69 if CompilationTarget.is_macos() else 122
"""This platform's EDQUOT: 122 on Linux, 69 on a Mac."""


def _expect(error: UnpackError, reason: String, text: String) raises:
    assert_equal(error.reason(), reason)
    assert_equal(String(error), text)


# Proves one error of each variant has the reason of its row and says what happened in the
# Rust words, and the six reasons are the tokens the hook contract accepts. Catches an error
# reported with the wrong reason token, a variant added without its row, and a respelled text.
def test_every_error_has_one_reason_and_says_what_happened() raises:
    _expect(
        UnpackError.no_space(IoError.os(28)),
        REASON_NO_SPACE,
        "no space left while publishing: No space left on device (os error 28)",
    )
    _expect(
        UnpackError.artifact_changed("1.5.0", "has no seal"),
        REASON_ARTIFACT_CHANGED,
        "version 1.5.0 is on the host but has no seal",
    )
    _expect(
        UnpackError.seal_unreadable("1.5.0", "x"),
        REASON_IO_ERROR,
        "the seal of version 1.5.0 cannot be read: x",
    )
    _expect(
        UnpackError.seal_schema("1.5.0", 2),
        REASON_DAEMON_TOO_OLD,
        "the seal of version 1.5.0 has schema 2, which this daemon does not read",
    )
    _expect(
        UnpackError.reserved_version("current"),
        REASON_RESERVED_VERSION,
        'the version "current" is a name the package directory holds for itself',
    )
    _expect(
        UnpackError.version_too_long("1.0"),
        REASON_VERSION_TOO_LONG,
        'the version "1.0" is too long for the names the package directory derives from it',
    )
    _expect(
        UnpackError.io("cannot open the stage", IoError.other("gone")),
        REASON_IO_ERROR,
        "cannot open the stage: gone",
    )
    assert_equal(REASON_NO_SPACE, "no_space")
    assert_equal(REASON_ARTIFACT_CHANGED, "artifact_changed")
    assert_equal(REASON_IO_ERROR, "io_error")
    assert_equal(REASON_DAEMON_TOO_OLD, "daemon_too_old")
    assert_equal(REASON_RESERVED_VERSION, "reserved_version")
    assert_equal(REASON_VERSION_TOO_LONG, "version_too_long")


# New in the Mojo port. Proves each constructor sets the kind and the fields of its variant and
# no other: the version, the reason it is changed, the schema found, the step that failed and
# the error beneath it. Catches a constructor that fills the wrong field.
def test_each_constructor_sets_the_fields_of_its_variant() raises:
    var changed = UnpackError.artifact_changed("1.5.0", "has no seal")
    assert_true(changed.kind == UnpackError.ARTIFACT_CHANGED)
    assert_equal(changed.version, "1.5.0")
    assert_equal(changed.why, "has no seal")
    var schema = UnpackError.seal_schema("1.5.0", 7)
    assert_true(schema.kind == UnpackError.SEAL_SCHEMA)
    assert_equal(schema.found, UInt64(7))
    var io = UnpackError.io("cannot open the stage", IoError.os(13))
    assert_true(io.kind == UnpackError.IO)
    assert_equal(io.what, "cannot open the stage")
    assert_equal(io.source.errno, 13)
    assert_true(UnpackError.no_space(IoError.os(28)).kind == UnpackError.NO_SPACE)
    assert_true(UnpackError.seal_unreadable("v", "w").kind == UnpackError.SEAL_UNREADABLE)
    assert_true(UnpackError.reserved_version("v").kind == UnpackError.RESERVED_VERSION)
    assert_true(UnpackError.version_too_long("v").kind == UnpackError.VERSION_TOO_LONG)


# New in the Mojo port. Proves a failed call on the disk is `NoSpace` for a full disk (ENOSPC, 28)
# and for an exceeded quota (EDQUOT, 122 on Linux and 69 on a Mac) and an `Io` naming what was being done for any other
# error, one of the package's own included. Catches a full disk reported as a retry of the same
# kind as a permission error.
def test_of_io_makes_no_space_of_a_full_disk_and_a_quota_and_io_of_the_rest() raises:
    var full = UnpackError.of_io("cannot write the seal", IoError.os(28))
    assert_true(full.kind == UnpackError.NO_SPACE)
    assert_equal(full.reason(), "no_space")
    var quota = UnpackError.of_io("cannot write the seal", IoError.os(EDQUOT))
    assert_true(quota.kind == UnpackError.NO_SPACE)
    var denied = UnpackError.of_io("cannot write the seal", IoError.os(13))
    assert_true(denied.kind == UnpackError.IO)
    assert_equal(String(denied), "cannot write the seal: Permission denied (os error 13)")
    var own = UnpackError.of_io("cannot read the filled tree", IoError.other("odd"))
    assert_true(own.kind == UnpackError.IO)
    assert_equal(own.reason(), "io_error")


# New in the Mojo port. Proves two errors are equal when they are the same variant with the same
# fields and not otherwise. Catches an equality that ignores the version.
def test_errors_compare_by_variant_and_fields() raises:
    assert_true(UnpackError.reserved_version("a") == UnpackError.reserved_version("a"))
    assert_true(UnpackError.reserved_version("a") != UnpackError.reserved_version("b"))
    assert_true(UnpackError.reserved_version("a") != UnpackError.version_too_long("a"))
    assert_false(UnpackError.seal_schema("a", 1) == UnpackError.seal_schema("a", 2))


# Proves the four modes of the version directory (docs: PACKAGES_MODE and SERVICE_MODE pass
# through, VERSION_MODE is root's alone, ARCHIVE_VERSION_MODE is what an earlier release made).
# Catches a mode changed by accident, which every host's directories would follow.
def test_the_modes_of_the_version_directory() raises:
    assert_equal(PACKAGES_MODE, 0o711)
    assert_equal(SERVICE_MODE, 0o711)
    assert_equal(VERSION_MODE, 0o700)
    assert_equal(ARCHIVE_VERSION_MODE, 0o555)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
