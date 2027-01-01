# =============================================================================
# kind.mojo -- the kinds of alert and what each kind is outside its derivation.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_kind.rs: `Kind` in the order `Alerts.List` answers in, its `alert=` token
# (`log_token`), its severity (`severity`), whether the rows of `alerts` note it (`noted_in_rows`) and its value in
# `hostkeeper.operator.v1` (`proto`). The derivations are in the modules of the alerts, one per kind.
#
# Differences from the Rust: the enum is a struct over an index with a comptime value for each kind (the convention of H2-H9);
# `Kind.all()` answers the kinds in order, in place of the derive of `Ord`; it prints as its log token.
#
# Not here: the derivations, which are derive.mojo's and those of the modules it calls.
# =============================================================================

from hostkeeper_proto.operator import AlertKind, AlertSeverity


@fieldwise_init
struct Kind(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The kind of an alert, in the order `Alerts.List` answers in. Ordered by that order."""

    var _index: Int
    comptime HALT = Kind(0)
    comptime WAITING_FOR_OPERATOR = Kind(1)
    comptime DUPLICATE = Kind(2)
    comptime DUPLICATE_CLAIM_PENDING = Kind(3)
    comptime FAILED_CANARY = Kind(4)
    comptime HELD_ON_BAD_VERSION = Kind(5)
    comptime ABANDONED_WHILE_UPDATING = Kind(6)
    comptime SILENT_HOST = Kind(7)
    comptime CERT_NEAR_EXPIRY = Kind(8)
    comptime STORE_UNREACHABLE = Kind(9)
    comptime TRUSTED_ROOT = Kind(10)
    comptime PREREQUISITE_FAILED = Kind(11)
    comptime XCODE_RELEASE_WAITING = Kind(12)
    comptime XCODE_VERSION_TAKEN = Kind(13)
    comptime UPDATES_DUE = Kind(14)
    comptime FAILED_UPDATE = Kind(15)
    comptime HOST_HALT = Kind(16)
    comptime MAINTENANCE_HALTED = Kind(17)
    comptime MAINTENANCE_NOT_BACK = Kind(18)
    comptime REPEATED_DEFERRAL = Kind(19)
    comptime HARDWARE_FAULT = Kind(20)
    comptime CAPACITY_REGRESSED = Kind(21)
    comptime STORAGE_FAILING = Kind(22)
    comptime UNEXPECTED_REBOOT = Kind(23)
    comptime SERVICE_UNHEALTHY = Kind(24)
    comptime SERVICE_CRASH_LOOP = Kind(25)
    comptime HOST_NOT_MONITORED = Kind(26)
    comptime BMC_MISSING = Kind(27)
    comptime SILENT_WHILE_UPDATING = Kind(28)
    comptime HOST_REFUSES_JOBS = Kind(29)

    @staticmethod
    def all() -> List[Kind]:
        """Every kind, once, in answer order."""
        var out = List[Kind]()
        for i in range(30):
            out.append(Kind(i))
        return out^

    def index(self) -> Int:
        """The place of the kind in answer order, from 0."""
        return self._index

    def log_token(self) -> StaticString:
        """The `alert=` token of the kind's log line, and its name in a record of the host's log."""
        if self._index == 0:
            return "halt"
        if self._index == 1:
            return "waiting_for_operator"
        if self._index == 2:
            return "duplicate"
        if self._index == 3:
            return "duplicate_claim"
        if self._index == 4:
            return "canary_failed"
        if self._index == 5:
            return "held_on_bad_version"
        if self._index == 6:
            return "exclude_abandon"
        if self._index == 7:
            return "silent_host"
        if self._index == 8:
            return "cert_near_expiry"
        if self._index == 9:
            return "store_unreachable"
        if self._index == 10:
            return "trusted_root"
        if self._index == 11:
            return "prerequisite_failed"
        if self._index == 12:
            return "xcode_release_waiting"
        if self._index == 13:
            return "xcode_version_taken"
        if self._index == 14:
            return "updates_due"
        if self._index == 15:
            return "failed_update"
        if self._index == 16:
            return "host_halt"
        if self._index == 17:
            return "maintenance_halted"
        if self._index == 18:
            return "maintenance_not_back"
        if self._index == 19:
            return "repeated_deferral"
        if self._index == 20:
            return "hardware_fault"
        if self._index == 21:
            return "capacity_regressed"
        if self._index == 22:
            return "storage_failing"
        if self._index == 23:
            return "unexpected_reboot"
        if self._index == 24:
            return "service_unhealthy"
        if self._index == 25:
            return "service_crash_loop"
        if self._index == 26:
            return "host_not_monitored"
        if self._index == 27:
            return "bmc_missing"
        if self._index == 28:
            return "silent_while_updating"
        return "host_refuses_jobs"

    def severity(self) -> AlertSeverity:
        """The severity of the kind's alerts, unless an alert carries one of its own."""
        var critical = [0, 2, 4, 7, 9, 15, 16, 17, 18, 19, 25, 28]
        for i in range(len(critical)):
            if critical[i] == self._index:
                return AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)
        return AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING)

    def noted_in_rows(self) -> Bool:
        """Whether the rows of `alerts` note the kind: every kind but those of host health, and `host_refuses_jobs`."""
        var held_back = [20, 21, 22, 23, 24, 25, 26, 27, 29]
        for i in range(len(held_back)):
            if held_back[i] == self._index:
                return False
        return True

    def proto(self) -> AlertKind:
        """The kind's value in `hostkeeper.operator.v1`: the kinds up to `trusted_root` are numbered from 1, those after it
        from 16 (12 to 15 are the MDM kinds the coordinator does not raise)."""
        if self._index <= 10:
            return AlertKind(self._index + 1)
        return AlertKind(self._index + 5)

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def __lt__(self, other: Self) -> Bool:
        return self._index < other._index

    def write_to(self, mut writer: Some[Writer]):
        """Writes the log token."""
        writer.write(self.log_token())
