# =============================================================================
# mac_tools.mojo -- the programs, paths and deadlines of a Mac the ssh code uses.
# =============================================================================
#
# The port of the constants of crates/hostkeeper-daemon/src/remote_login_probe.rs (`DSCL`, `SSHD_SERVICE`, `SSHD_PLIST`,
# `ACCESS_SSH_GROUP`, `STEP_DEADLINE`), of `DSEDITGROUP` of mac_ssh.rs, and of the `launchctl` program and the tool deadline of
# the launchd crate and mac.rs, that `login_account`, `mac_ssh` and the Mac's sshd host share.
#
# Deviations from the Rust:
#   * The Rust holds the program inside each `Launchctl` port; `ToolRunner` here takes the program with every call, so the
#     programs are constants the callers pass (`LAUNCHCTL`, `DSCL`, `DSEDITGROUP`).
#   * The deadlines are seconds (`UInt64`), the unit of `run` of `ToolRunner`, where Rust holds a `Duration`.
# =============================================================================

comptime DSCL = "/usr/bin/dscl"
"""The directory service tool."""
comptime LAUNCHCTL = "/bin/launchctl"
"""The service manager's tool."""
comptime DSEDITGROUP = "/usr/sbin/dseditgroup"
"""The tool that edits a directory service group."""
comptime SSHD_SERVICE = "system/com.openssh.sshd"
"""The service target of sshd's job."""
comptime SSHD_PLIST = "/System/Library/LaunchDaemons/ssh.plist"
"""The plist of sshd's job."""
comptime ACCESS_SSH_GROUP = "/Groups/com.apple.access_ssh"
"""The directory service record of the group whose members may log in by ssh."""
comptime STEP_DEADLINE_SECS: UInt64 = 20
"""How long a step's tool may run."""
comptime TOOL_DEADLINE_SECS: UInt64 = 30
"""How long a tool of the Mac's sshd host may run."""
