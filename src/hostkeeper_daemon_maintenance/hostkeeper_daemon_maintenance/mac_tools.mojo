# =============================================================================
# mac_tools.mojo -- the programs, files and deadlines the collectors of a Mac's maintenance look run.
# =============================================================================
#
# The names of the Mac's programs and the deadlines each collector gives them, one place for the six collectors of `look_*` and the
# probe kind. The programs `sw_vers`, `softwareupdate`, `pkgutil`, `xcode-select` and the Command Line Tools' compiler and package
# are those of crates/hostkeeper-daemon/src/xcode_clt.rs, which `hostkeeper_daemon_mac.xcode_clt` ports and this module names again
# (one value each, read from there); the others are the constants of maintenance_mac.rs (`FDESETUP`, `DATA_VOLUME`),
# maintenance_account.rs (`SYSADMINCTL`), maintenance_boot.rs (`SYSCTL`) and remote_login_probe.rs (`DSCL`).
#
# Deviations from the Rust: the deadlines are seconds (`UInt64`), not `Duration`; `ACCOUNT_DEADLINE_SECS` and
# `XCODE_SELECT_DEADLINE_SECS` are the 60 seconds the Rust files give their own programs.
#
# Not ported: nothing of the constants.
# =============================================================================

from hostkeeper_daemon_mac import xcode_clt

comptime PKGUTIL = xcode_clt.PKGUTIL
"""The package-receipt tool."""
comptime XCODE_SELECT = xcode_clt.XCODE_SELECT
"""The tool that names the selected developer directory."""
comptime SW_VERS = xcode_clt.SW_VERS
"""The tool that prints the macOS version."""
comptime SOFTWAREUPDATE = xcode_clt.SOFTWAREUPDATE
"""The tool that lists and installs macOS updates."""
comptime CLANG = xcode_clt.CLANG
"""The Command Line Tools' compiler, whose presence on disk says the tools' files are there."""
comptime CLT_PACKAGE = xcode_clt.CLT_PACKAGE
"""The package id of the Command Line Tools' receipt."""
comptime LOOK_DEADLINE_SECS: UInt64 = xcode_clt.LOOK_DEADLINE_SECS
"""How long a program of the look may run."""
comptime LIST_DEADLINE_SECS: UInt64 = xcode_clt.LIST_DEADLINE_SECS
"""How long the listings of `softwareupdate` may run."""

comptime FDESETUP = "/usr/bin/fdesetup"
"""The tool that answers for FileVault."""
comptime DATA_VOLUME = "/System/Volumes/Data"
"""The data volume, whose free space an update needs."""
comptime SYSADMINCTL = "/usr/sbin/sysadminctl"
"""The tool that tells whether an account holds a Secure Token."""
comptime SYSCTL = "/usr/sbin/sysctl"
"""The tool that reads the kernel's values."""
comptime DSCL = "/usr/bin/dscl"
"""The directory-service tool."""
comptime ACCOUNT_DEADLINE_SECS: UInt64 = 60
"""How long a program of the update account's look may run."""
comptime XCODE_SELECT_DEADLINE_SECS: UInt64 = 60
"""How long `xcode-select` may run."""
