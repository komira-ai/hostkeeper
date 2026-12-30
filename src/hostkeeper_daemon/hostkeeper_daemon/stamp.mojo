# =============================================================================
# stamp.mojo -- the version the binary prints.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/stamp.rs: `hostkeeper X.Y.Z+<first 12 hex digits of the commit>` for a release
# build, `hostkeeper X.Y.Z` for a developer build. The commit is a build-time input (a full 40-digit lowercase hex commit, or
# none), never configuration read by the running program.
#
# Deviations from the Rust:
#   * `VERSION` is the crate's version as `hostkeeper_hk.version.VERSION` has it; a build step that injects the release commit
#     is step H24's, so `RELEASE_COMMIT` is empty (none) here, and `release_commit()` answers it as an `Optional`.
#   * A commit that is not valid fails the build in Rust (`COMMIT_IS_VALID`); here `commit_is_valid()` says it and the test
#     of this module checks it.
# =============================================================================

comptime VERSION = "0.1.0"
"""The version of this binary."""

comptime RELEASE_COMMIT = ""
"""The commit this binary was built from; empty when the build was given none."""


def is_commit(commit: String) -> Bool:
    """Whether `commit` is exactly 40 lowercase hex digits."""
    var bytes = commit.as_bytes()
    if len(bytes) != 40:
        return False
    for b in bytes:
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        var lower = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
        if not (digit or lower):
            return False
    return True


def is_valid_input(commit: Optional[String]) -> Bool:
    """Whether a build's commit is acceptable: absent, or a full commit (`is_commit`)."""
    if commit:
        return is_commit(commit.value())
    return True


def commit_of(text: String) -> Optional[String]:
    """`text` as an `Optional` commit: none when it is empty (a build given no commit)."""
    if text == "":
        return None
    return Optional[String](text.copy())


def release_commit() -> Optional[String]:
    """`RELEASE_COMMIT` as an `Optional`: none when it is empty."""
    return commit_of(String(RELEASE_COMMIT))


def commit_is_valid() -> Bool:
    """Whether `RELEASE_COMMIT` is acceptable."""
    return is_valid_input(release_commit())


def version_text(version: String, commit: Optional[String]) -> String:
    """The text after the program name: `version` and, for a release build, `+` and the first 12 bytes of `commit` (a shorter commit whole)."""
    if not commit:
        return version.copy()
    var text = commit.value().copy()
    var bytes = text.as_bytes()
    var cut_ok = len(bytes) >= 12
    if cut_ok and len(bytes) > 12:
        # `str::get(..12)` is `None` inside a character: the byte at 12 must start one.
        cut_ok = (Int(bytes[12]) & 0xC0) != 0x80
    if cut_ok:
        return version + "+" + String(text[byte=:12])
    return version + "+" + text


def version() -> String:
    """The version of this binary, as `--version` prints it after `hostkeeper `."""
    return version_text(String(VERSION), release_commit())
