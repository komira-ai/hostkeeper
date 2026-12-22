# =============================================================================
# hello/version.mojo -- the version hello reports and serves.
# =============================================================================
#
# Port of `VERSION`, `FAIL_READY_SUFFIX` and `served_version` of
# examples/hello/src/lib.rs. The Rust program takes its version from the
# workspace (`CARGO_PKG_VERSION`); this one is a literal, the workspace's
# version when it was written, and nothing ties it to the root Cargo.toml: a
# release of the Mojo program sets it, and the tests that name it, by hand.
# =============================================================================

comptime VERSION = "0.1.0"
"""The version this program reports: `hello <VERSION>` for `--version`, and
the body of `GET /version`."""

comptime FAIL_READY_SUFFIX = "-fail-ready"
"""What the failing build's version is `VERSION` followed by: its package
carries `<version>-fail-ready` and starts the server with `--fail-ready`."""


def served_version(fail_ready: Bool) -> String:
    """The version `GET /version` answers: `VERSION`, or, started with
    `--fail-ready`, `VERSION` followed by `FAIL_READY_SUFFIX`, so that
    `/version` tells the two builds apart."""
    if fail_ready:
        return String(VERSION) + FAIL_READY_SUFFIX
    return String(VERSION)
