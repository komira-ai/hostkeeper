# =============================================================================
# version.mojo -- the version the program prints: `hostkeeper-coordinator X.Y.Z+<12 hex | unknown>`.
# =============================================================================
#
# The port of the text of crates/hostkeeper-coordinator/src/stamp.rs (`version`, `short_commit`): the package version, `+`, and the
# first 12 digits of the commit the build was made from, or `unknown` where there is none.
#
# Differences from the Rust, stated:
# - The Rust build takes the commit from `RELEASE_COMMIT` (40 lowercase hex digits, a malformed one fails the build) or from the
#   checkout's `build.rs`. Here `COMMIT` is a constant of the release, `""` for a build that has none; `version_text` gives the
#   first 12 digits of a 40-digit lowercase hex commit, a 12-digit one as it is, and `unknown` for an empty or any other text
#   (a program that prints a wrong stamp is worse than one that prints `unknown`, and there is no build to fail here).
# - `VERSION` is the workspace's version when this was written, as the other Mojo programs of this repository have it; a release
#   sets it.
# =============================================================================

comptime PROGRAM = "hostkeeper-coordinator"
"""The program's name: the start of `--version`, of usage lines and of the error line."""

comptime VERSION = "0.1.0"
"""The version `--version` reports."""

comptime COMMIT = ""
"""The commit the build was made from, 40 lowercase hex digits; empty for a build that has none (printed `unknown`)."""

comptime SHORT_COMMIT: Int = 12
"""How many hex digits of the commit the program prints."""


def _is_lower_hex(b: UInt8) -> Bool:
    return (b >= 48 and b <= 57) or (b >= 97 and b <= 102)


def _all_lower_hex(text: String) -> Bool:
    for b in text.as_bytes():
        if not _is_lower_hex(b):
            return False
    return True


def short_commit(commit: String) -> String:
    """The digits of `commit` the program prints: the first 12 of a 40-digit lowercase hex commit, a 12-digit lowercase hex text as
    it is, and `unknown` for anything else (the empty text included)."""
    var width = commit.byte_length()
    if width == 40 and _all_lower_hex(commit):
        return String(commit[byte=:12])
    if width == SHORT_COMMIT and _all_lower_hex(commit):
        return commit.copy()
    return String("unknown")


def version_text(version: String, commit: String) -> String:
    """`<version>+<commit digits>`: what follows `hostkeeper-coordinator ` in `--version`."""
    return String(version, "+", short_commit(commit))


def version_line() -> String:
    """`hostkeeper-coordinator <version>+<commit digits>`: the line `--version` prints (without its line end)."""
    return String(PROGRAM, " ", version_text(String(VERSION), String(COMMIT)))
