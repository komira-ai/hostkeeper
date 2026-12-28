# =============================================================================
# repository_lock.mojo -- the host-wide installer lock (packages.md section 5.2) of the repository installer.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/lock.rs. `activate`, `remove` and the dependency check of every
# service hold it while their tool runs, so two services never run the package manager at once. It is the same advisory
# lock on one file of the daemon's state directory as the `macos-pkg` installer's (`hostkeeper_install.lock`: the Rust crate
# writes it twice, once in each installer); the Mojo port keeps one, and this module names it for the repository
# installer.
#
# Deviations from the Rust: `InstallerLock` and `Held` are those of `hostkeeper_install.lock`; `Held` unlocks the file when
# it is destroyed (`_ = held^` ends it, as `drop(held)` does), and answers a second descriptor of its file through
# `duplicate()`.
# =============================================================================

from hostkeeper_install.lock import Held as _Held, InstallerLock as _InstallerLock

comptime InstallerLock = _InstallerLock
"""The lock file, `<packages>/../installer.lock` on a host."""

comptime Held = _Held
"""The lock, held until it is destroyed."""
