# =============================================================================
# test_alerts_kind.mojo -- the kinds of alert: their order, their log tokens, their severities and their wire values (kind.mojo).
# =============================================================================
#
# Ports the four tests of crates/hostkeeper-coordinator/src/alerts_kind_tests.rs: `only_the_kinds_before_host_health_are_noted_in_the_rows`,
# `a_silent_host_is_critical_and_the_hardware_kinds_default_to_warning`, `every_kind_keeps_its_token_severity_and_wire_value` and
# `the_list_holds_every_kind_once_in_answer_order_with_distinct_tokens_and_values`. Every one is ported.
#
# New: the wire name of each kind is held to the generated enum's number (a value the table names but the enum does not carry would
# fail the build of the table), the kinds print as their log token, and a kind orders before the one after it (the order of the answer
# `Alerts.List` gives).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_coordinator_alerts.kind import Kind


def _critical() -> AlertSeverity:
    return AlertSeverity(AlertSeverity.ALERT_SEVERITY_CRITICAL)


def _warning() -> AlertSeverity:
    return AlertSeverity(AlertSeverity.ALERT_SEVERITY_WARNING)


def _health_kinds() -> List[Kind]:
    """The kinds of host health and `host_refuses_jobs`: the kinds not noted in the rows."""
    var out = List[Kind]()
    out.append(Kind.HARDWARE_FAULT)
    out.append(Kind.CAPACITY_REGRESSED)
    out.append(Kind.STORAGE_FAILING)
    out.append(Kind.UNEXPECTED_REBOOT)
    out.append(Kind.SERVICE_UNHEALTHY)
    out.append(Kind.SERVICE_CRASH_LOOP)
    out.append(Kind.HOST_NOT_MONITORED)
    out.append(Kind.BMC_MISSING)
    out.append(Kind.HOST_REFUSES_JOBS)
    return out^


def _listed(kinds: List[Kind], kind: Kind) -> Bool:
    for i in range(len(kinds)):
        if kinds[i] == kind:
            return True
    return False


# Proves: the kinds of host health (the hardware kinds, `host_not_monitored` and the two service kinds) and `host_refuses_jobs` are
# not noted in the rows of `alerts` and every kind before them is.
# Catches: a host-health kind noted in the rows, whose key holds no finding, `host_refuses_jobs` noted there, whose row a coordinator
# that has not yet read the job server would delete, and a kind from before host health left out of the rows, which the coordinators of
# one database no longer log once.
def test_only_the_kinds_before_host_health_are_noted_in_the_rows() raises:
    var health = _health_kinds()
    var all = Kind.all()
    var noted = 0
    for i in range(len(all)):
        assert_equal(all[i].noted_in_rows(), not _listed(health, all[i]), String(all[i]))
        if all[i].noted_in_rows():
            noted += 1
    assert_equal(noted, len(all) - len(health))


# Proves: `silent_host` and `service_crash_loop` are critical (a host that stopped heartbeating, or a service restarting over and over,
# is a risk now), and the kinds derived from a host's hardware, and `service_unhealthy`, are warnings by default: their alerts carry a
# severity of their own.
# Catches: `silent_host` left at warning, and a hardware kind that answers critical for every record whatever the record's severity.
def test_a_silent_host_is_critical_and_the_hardware_kinds_default_to_warning() raises:
    assert_equal(Kind.SILENT_HOST.severity().number(), _critical().number())
    var warned = List[Kind]()
    warned.append(Kind.HARDWARE_FAULT)
    warned.append(Kind.STORAGE_FAILING)
    warned.append(Kind.CAPACITY_REGRESSED)
    warned.append(Kind.UNEXPECTED_REBOOT)
    warned.append(Kind.SERVICE_UNHEALTHY)
    warned.append(Kind.HOST_NOT_MONITORED)
    warned.append(Kind.BMC_MISSING)
    for i in range(len(warned)):
        assert_equal(warned[i].severity().number(), _warning().number(), String(warned[i]))
    assert_equal(Kind.SERVICE_CRASH_LOOP.severity().number(), _critical().number())


def _row(token: String, critical: Bool, number: Int, name: String) -> String:
    return token + "|" + ("critical" if critical else "warning") + "|" + String(number) + "|" + name


def _table() -> List[String]:
    var out = List[String]()
    out.append(_row("halt", True, 1, "ALERT_KIND_HALT"))
    out.append(_row("waiting_for_operator", False, 2, "ALERT_KIND_WAITING_FOR_OPERATOR"))
    out.append(_row("duplicate", True, 3, "ALERT_KIND_DUPLICATE"))
    out.append(_row("duplicate_claim", False, 4, "ALERT_KIND_DUPLICATE_CLAIM_PENDING"))
    out.append(_row("canary_failed", True, 5, "ALERT_KIND_FAILED_CANARY"))
    out.append(_row("held_on_bad_version", False, 6, "ALERT_KIND_HELD_ON_BAD_VERSION"))
    out.append(_row("exclude_abandon", False, 7, "ALERT_KIND_ABANDONED_WHILE_UPDATING"))
    out.append(_row("silent_host", True, 8, "ALERT_KIND_SILENT_HOST"))
    out.append(_row("cert_near_expiry", False, 9, "ALERT_KIND_CERT_NEAR_EXPIRY"))
    out.append(_row("store_unreachable", True, 10, "ALERT_KIND_STORE_UNREACHABLE"))
    out.append(_row("trusted_root", False, 11, "ALERT_KIND_TRUSTED_ROOT"))
    out.append(_row("prerequisite_failed", False, 16, "ALERT_KIND_PREREQUISITE_FAILED"))
    out.append(_row("xcode_release_waiting", False, 17, "ALERT_KIND_XCODE_RELEASE_WAITING"))
    out.append(_row("xcode_version_taken", False, 18, "ALERT_KIND_XCODE_VERSION_TAKEN"))
    out.append(_row("updates_due", False, 19, "ALERT_KIND_UPDATES_DUE"))
    out.append(_row("failed_update", True, 20, "ALERT_KIND_FAILED_UPDATE"))
    out.append(_row("host_halt", True, 21, "ALERT_KIND_HOST_HALT"))
    out.append(_row("maintenance_halted", True, 22, "ALERT_KIND_MAINTENANCE_HALTED"))
    out.append(_row("maintenance_not_back", True, 23, "ALERT_KIND_MAINTENANCE_NOT_BACK"))
    out.append(_row("repeated_deferral", True, 24, "ALERT_KIND_REPEATED_DEFERRAL"))
    out.append(_row("hardware_fault", False, 25, "ALERT_KIND_HARDWARE_FAULT"))
    out.append(_row("capacity_regressed", False, 26, "ALERT_KIND_CAPACITY_REGRESSED"))
    out.append(_row("storage_failing", False, 27, "ALERT_KIND_STORAGE_FAILING"))
    out.append(_row("unexpected_reboot", False, 28, "ALERT_KIND_UNEXPECTED_REBOOT"))
    out.append(_row("service_unhealthy", False, 29, "ALERT_KIND_SERVICE_UNHEALTHY"))
    out.append(_row("service_crash_loop", True, 30, "ALERT_KIND_SERVICE_CRASH_LOOP"))
    out.append(_row("host_not_monitored", False, 31, "ALERT_KIND_HOST_NOT_MONITORED"))
    out.append(_row("bmc_missing", False, 32, "ALERT_KIND_BMC_MISSING"))
    out.append(_row("silent_while_updating", True, 33, "ALERT_KIND_SILENT_WHILE_UPDATING"))
    out.append(_row("host_refuses_jobs", False, 34, "ALERT_KIND_HOST_REFUSES_JOBS"))
    return out^


# Proves: every kind, in the order `Alerts.List` answers them, has exactly its `alert=` token, its severity and its `operator.proto`
# value, by number and by name.
# Catches: a kind whose log token, severity or wire value changed, and one left out of the list.
def test_every_kind_keeps_its_token_severity_and_wire_value() raises:
    var all = Kind.all()
    var want = _table()
    assert_equal(len(all), len(want))
    for i in range(len(all)):
        var wire = all[i].proto()
        var severity = "critical" if all[i].severity().number() == _critical().number() else "warning"
        var row = _row(String(all[i].log_token()), severity == "critical", wire.number(), wire.json_name())
        assert_equal(row, want[i], String(i))


# Proves: the list holds every kind once, each at its own place, strictly ascending, with distinct log tokens and distinct wire values
# and none of them `ALERT_KIND_UNSPECIFIED`.
# Catches: a kind missing from the list or listed twice, the list out of the order `Alerts.List` answers in, and two kinds sharing a log
# token or a wire value.
def test_the_list_holds_every_kind_once_in_answer_order_with_distinct_tokens_and_values() raises:
    var all = Kind.all()
    assert_equal(len(all), 30)
    var tokens = List[String]()
    var values = List[Int]()
    for place in range(len(all)):
        assert_equal(all[place].index(), place, String(all[place]))
        if place > 0:
            assert_true(all[place - 1] < all[place])
            assert_false(all[place] < all[place - 1])
            assert_false(all[place] < all[place])
        var token = String(all[place].log_token())
        for i in range(len(tokens)):
            assert_true(tokens[i] != token, token)
        tokens.append(token^)
        var value = all[place].proto().number()
        for i in range(len(values)):
            assert_true(values[i] != value, String(value))
        assert_true(value != AlertKind.ALERT_KIND_UNSPECIFIED)
        values.append(value)


# Proves: a kind prints as its log token and is equal to itself only.
# Catches: a kind that prints as its number, and an equality that holds across kinds.
def test_a_kind_prints_as_its_log_token() raises:
    assert_equal(String(Kind.DUPLICATE_CLAIM_PENDING), "duplicate_claim")
    assert_true(Kind.HALT == Kind.HALT)
    assert_true(Kind.HALT != Kind.HOST_HALT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
