# =============================================================================
# version.mojo -- the version `hk --version` prints.
# =============================================================================
#
# The Rust `hk` takes its version from the workspace (`CARGO_PKG_VERSION`) and
# the commit of a release build (crates/hostkeeper-hk/src/stamp.rs); this one
# is a literal, the workspace's version when it was written, as the Mojo hello
# does (examples/hello/mojo/hello/version.mojo). No release build of this
# program exists yet, so its stamp is the version alone, as a developer build
# of the Rust `hk` prints it.
# =============================================================================

comptime VERSION = "0.1.0"
"""The version this program reports: `hk <VERSION>` for `--version`."""
