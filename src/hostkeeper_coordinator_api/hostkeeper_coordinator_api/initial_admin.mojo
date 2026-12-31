# =============================================================================
# initial_admin.mojo -- the initial-admin file: the first owner a coordinator adopts from a file the operator wrote.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/initial_admin.rs. FOUNDATION SHELL: `InitialAdmin` below is the contract the
# `Api` is built over (`Api.initial_admin`: none when `--initial-admin-file` is not given); the accounts work of this step adds
# `InitialAdminError`, `Outcome`, `read`, `look`, the expiry, `adopt_initial_admin` and `delete_if_adopted` (the last is what
# the password change and the reset of a password call: the file is deleted once its user has chosen a password), and may add
# private fields (its password settings and clock); it keeps every name here.
# =============================================================================

comptime MAX_VALID_SECS: UInt64 = 3600
"""The longest an initial password may be valid for, whatever `--initial-password-secs` says."""


struct InitialAdmin(Copyable, Movable):
    """The file an initial admin is read from, and how long its password may be valid."""

    var path: String
    """`--initial-admin-file`."""
    var max_secs: UInt64
    """`--initial-password-secs`, at most `MAX_VALID_SECS`."""

    def __init__(out self, path: String, max_secs: UInt64 = MAX_VALID_SECS):
        self.path = path.copy()
        self.max_secs = max_secs if max_secs < MAX_VALID_SECS else MAX_VALID_SECS
