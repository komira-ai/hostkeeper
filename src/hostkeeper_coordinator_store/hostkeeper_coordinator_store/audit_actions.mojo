# =============================================================================
# audit_actions.mojo -- the action strings of the audit, the audit-only actions, and the entries `about` and `from_peer` make.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/audit_actions.rs. Every `pub const NAME: &str` is a `comptime NAME:
# StaticString` with the Rust text (the strings are API: the audit list's filter matches them). `AuditOnly` is the Rust
# enum of the actions that change no state, `ALL` in the order of the design (`all()`); `about` and `from_peer` make an
# entry that names a subject or a peer.
#
# Differences from the Rust code: the `impl AuditBy + ?Sized` argument is a type parameter `B: AuditBy`; the enum is a
# struct over an index with a comptime constant for each case (as `Scope` is).
# =============================================================================

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry


# Login, logout and the account actions of the console's users and API tokens.
comptime LOGIN: StaticString = "login"
"""The action `login`."""
comptime LOGIN_FAILED: StaticString = "login_failed"
"""The action `login_failed`."""
comptime LOGIN_LOCKED: StaticString = "login_locked"
"""The action `login_locked`."""
comptime LOGOUT: StaticString = "logout"
"""The action `logout`."""
comptime PASSWORD_CHANGED: StaticString = "password_changed"
"""The action `password_changed`."""
comptime PASSWORD_RESET: StaticString = "password_reset"
"""The action `password_reset`."""
comptime USER_BOOTSTRAP: StaticString = "user_bootstrap"
"""The action `user_bootstrap`."""
comptime INITIAL_PASSWORD_EXPIRED: StaticString = "initial_password_expired"
"""The action `initial_password_expired`."""
comptime USER_CREATE: StaticString = "user_create"
"""The action `user_create`."""
comptime USER_DISABLE: StaticString = "user_disable"
"""The action `user_disable`."""
comptime USER_ENABLE: StaticString = "user_enable"
"""The action `user_enable`."""
comptime USER_DELETE: StaticString = "user_delete"
"""The action `user_delete`."""
comptime API_TOKEN_CREATE: StaticString = "api_token_create"
"""The action `api_token_create`."""
comptime API_TOKEN_REVOKE: StaticString = "api_token_revoke"
"""The action `api_token_revoke`."""

# The actions of the MDM setup (docs/design).
comptime MDM_PUSH_CSR: StaticString = "mdm_push_csr"
"""The action `mdm_push_csr`."""
comptime MDM_PUSH_REPLY_PUT: StaticString = "mdm_push_reply_put"
"""The action `mdm_push_reply_put`."""
comptime MDM_PUSH_CERT_PUT: StaticString = "mdm_push_cert_put"
"""The action `mdm_push_cert_put`."""
comptime MDM_ABM_CERT_GET: StaticString = "mdm_abm_cert_get"
"""The action `mdm_abm_cert_get`."""
comptime MDM_ABM_TOKEN_PUT: StaticString = "mdm_abm_token_put"
"""The action `mdm_abm_token_put`."""
comptime MDM_NAME_SET: StaticString = "mdm_name_set"
"""The action `mdm_name_set`."""
comptime MDM_TLS_PUT: StaticString = "mdm_tls_put"
"""The action `mdm_tls_put`."""
comptime MDM_ACME_CREDENTIAL_PUT: StaticString = "mdm_acme_credential_put"
"""The action `mdm_acme_credential_put`."""
comptime MDM_SECRET_PUT: StaticString = "mdm_secret_put"
"""The action `mdm_secret_put`."""
comptime MDM_SETTING_SET: StaticString = "mdm_setting_set"
"""The action `mdm_setting_set`."""
comptime MDM_VERIFY: StaticString = "mdm_verify"
"""The action `mdm_verify`."""

# The actions of an MDM enrolment the gate decided.
comptime MDM_ENROLLMENT_REPLACED: StaticString = "mdm_enrollment_replaced"
"""The action `mdm_enrollment_replaced`."""
comptime MDM_REPLACE_REFUSED: StaticString = "mdm_replace_refused"
"""The action `mdm_replace_refused`."""
comptime MDM_SERIAL_MISMATCH: StaticString = "mdm_serial_mismatch"
"""The action `mdm_serial_mismatch`."""
comptime MDM_CA_CREATED: StaticString = "mdm_ca_created"
"""The action `mdm_ca_created`."""
comptime MDM_ENROLL_DECLINED: StaticString = "mdm_enroll_declined"
"""The action `mdm_enroll_declined`."""
comptime MDM_ENROLL_HELD: StaticString = "mdm_enroll_held"
"""The action `mdm_enroll_held`."""
comptime MDM_ENROLL_CONFIRMED: StaticString = "mdm_enroll_confirmed"
"""The action `mdm_enroll_confirmed`."""

# The audit-only actions of the console: they change no state and stay out of the ring.
comptime CONSOLE_OPEN: StaticString = "console_open"
"""The action `console_open`."""
comptime CONSOLE_CLOSE: StaticString = "console_close"
"""The action `console_close`."""
comptime CONSOLE_DENIED: StaticString = "console_denied"
"""The action `console_denied`."""
comptime POWER_ACTION: StaticString = "power_action"
"""The action `power_action`."""
comptime BOOT_DEVICE_SET: StaticString = "boot_device_set"
"""The action `boot_device_set`."""
comptime CONSOLE_COORDINATOR_START: StaticString = "console_coordinator_start"
"""The action `console_coordinator_start`."""

# The actions of the Xcode store.
comptime XCODE_PUT: StaticString = "xcode_put"
"""The action `xcode_put`."""
comptime XCODE_REMOVE: StaticString = "xcode_remove"
"""The action `xcode_remove`."""
comptime XCODE_PARTIAL_REMOVE: StaticString = "xcode_partial_remove"
"""The action `xcode_partial_remove`."""

# The actions of the maintenance runs and the alerts.
comptime MAINTENANCE_SCHEDULE: StaticString = "maintenance_schedule"
"""The action `maintenance_schedule`."""
comptime MAINTENANCE_CANCEL: StaticString = "maintenance_cancel"
"""The action `maintenance_cancel`."""
comptime MAINTENANCE_RETRY_HOST: StaticString = "maintenance_retry_host"
"""The action `maintenance_retry_host`."""
comptime MAINTENANCE_PUT_BACK: StaticString = "maintenance_put_back"
"""The action `maintenance_put_back`."""
comptime MAINTENANCE_START: StaticString = "maintenance_start"
"""The action `maintenance_start`."""
comptime MAINTENANCE_STEP: StaticString = "maintenance_step"
"""The action `maintenance_step`."""
comptime ALERT_ACKNOWLEDGE: StaticString = "alert_acknowledge"
"""The action `alert_acknowledge`."""
comptime ALERT_REBASELINE: StaticString = "alert_rebaseline"
"""The action `alert_rebaseline`."""


struct AuditOnly(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """An action that only the audit keeps: it changes no state, so the ring leaves it out (`AuditOnly`)."""

    var _index: UInt8

    comptime CONSOLE_OPEN = AuditOnly(0)
    """A console was opened."""
    comptime CONSOLE_CLOSE = AuditOnly(1)
    """A console was closed."""
    comptime CONSOLE_DENIED = AuditOnly(2)
    """A console was refused."""
    comptime POWER_ACTION = AuditOnly(3)
    """A power action was asked of a host."""
    comptime BOOT_DEVICE_SET = AuditOnly(4)
    """A boot device was set."""
    comptime CONSOLE_COORDINATOR_START = AuditOnly(5)
    """The coordinator started its console."""

    def __init__(out self, index: UInt8):
        self._index = index

    @staticmethod
    def all() -> List[AuditOnly]:
        """Every audit-only action, in the order of the design (`AuditOnly::ALL`)."""
        var out = List[AuditOnly]()
        for i in range(6):
            out.append(AuditOnly(UInt8(i)))
        return out^

    def as_str(self) -> StaticString:
        """The action's string."""
        if self._index == 0:
            return CONSOLE_OPEN
        if self._index == 1:
            return CONSOLE_CLOSE
        if self._index == 2:
            return CONSOLE_DENIED
        if self._index == 3:
            return POWER_ACTION
        if self._index == 4:
            return BOOT_DEVICE_SET
        return CONSOLE_COORDINATOR_START

    @staticmethod
    def is_audit_only(action: String) -> Bool:
        """Whether `action` is one the audit alone keeps."""
        for only in Self.all():
            if only.as_str() == action:
                return True
        return False

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


def about[B: AuditBy](by: B, action: String, subject: String) -> AuditEntry:
    """An entry by `by` for `action` that concerns the user or API token `subject`; no other field is set."""
    var entry = AuditEntry.of(by, action)
    entry.subject = Optional[String](subject.copy())
    return entry^


def from_peer[B: AuditBy](by: B, action: String, source: String) -> AuditEntry:
    """An entry by `by` for `action` that came from the peer address `source`; no other field is set."""
    var entry = AuditEntry.of(by, action)
    entry.source = Optional[String](source.copy())
    return entry^
