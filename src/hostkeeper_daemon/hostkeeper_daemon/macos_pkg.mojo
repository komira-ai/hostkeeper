# =============================================================================
# macos_pkg.mojo -- the `macos-pkg` installer's ports: the seam shell of step H29.
# =============================================================================
#
# The port of the ports of crates/hostkeeper-daemon/src/macos_pkg.rs (`MacosPkgPorts`: the Mac's signers file, its installer and
# `pkgutil`). The Mac is step H29: this daemon runs no `macos-pkg` installer, so `MacosPkgPorts` is empty and `RepositoryPorts`
# holds none (`macos_pkg` is none on every host H20 runs on). The stage, activate, remove and drift steps of `Repository`
# for a `macos-pkg` entry raise a `Failure` of the reason `io_error` whose detail is `NO_MACOS_PKG`; the stage reply is
# `finished(none)`. H29 fills this module: the fields of the Rust `MacosPkgPorts` and the bodies of those steps.
# =============================================================================

comptime NO_MACOS_PKG = "this daemon runs no macos-pkg installer: it is no Mac with a signers file, installer and pkgutil"
"""What a step for a `macos-pkg` entry says on a host that has no such installer."""


struct MacosPkgPorts(Copyable, Movable):
    """What the `macos-pkg` installer works with on a Mac: the signers file, the installer and `pkgutil`. Empty until step H29."""

    def __init__(out self):
        pass
