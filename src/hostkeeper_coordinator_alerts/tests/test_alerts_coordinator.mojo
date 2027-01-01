# =============================================================================
# test_alerts_coordinator.mojo -- the thresholds of the alerts that are a matter of time or of a count, and the flags that set them
# (thresholds.mojo).
# =============================================================================
#
# Ports the two flag tests of crates/hostkeeper-coordinator/src/alerts_coordinator_tests.rs:
# `the_alert_flags_set_the_thresholds_and_default_to_300_s_and_14_days` and
# `the_service_alert_flags_set_their_thresholds_and_default_to_600_s_5_restarts_and_600_s`, over `AlertFlags.thresholds()`.
#
# Not ported: the clap half of both (the parse of `--alert-silent-host-secs 0` and `--alert-unhealthy-secs 0` refused as a value
# validation error, and the parse of each flag from a command line): the flags' registration and parsing are step H14's, here the flags
# are data. The three tests over a coordinator (`alerts_list_takes_the_operator_token_and_answers_the_coordinators_time`,
# `the_enrollment_store_alerts_read_the_store`, `an_unreadable_enrollment_store_is_store_failed`) are the observation's: they are
# ported in test_alerts_observe.mojo with `observe_alerts`. The observation loop (`the_coordinator_observes_its_alerts_every_interval`)
# is step H14's.
#
# New: `refused` holds the two flags the Rust's parser refuses at 0 (`alert_silent_host_secs`, `alert_unhealthy_secs`) to that rule, so
# step H14 parses against one statement of it.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_alerts.thresholds import (
    DEFAULT_CAUSE_WINDOW_SECS,
    DEFAULT_CERT_WINDOW_SECS,
    DEFAULT_RESTARTS,
    DEFAULT_SILENT_HOST_SECS,
    DEFAULT_UNHEALTHY_SECS,
    AlertFlags,
    Thresholds,
)


# Proves: without the flags the alerts are derived with 300 s of silence and a 14-day certificate window; `--alert-silent-host-secs`
# and `--alert-cert-window-secs` set each threshold, and only its own; a window of 0 s (alert only once expired) is taken.
# Catches: a default that is not the documented one, the two values crossed on their way to the derivation.
def test_the_alert_flags_set_the_thresholds_and_default_to_300_s_and_14_days() raises:
    var default = AlertFlags().thresholds()
    assert_equal(default.silent_after, 300)
    assert_equal(default.cert_window_secs, 1_209_600)
    assert_equal(default.unhealthy_secs, 600)
    assert_equal(default.restarts, 5)
    assert_equal(default.cause_window_secs, 600)
    assert_true(default == Thresholds())
    assert_equal(DEFAULT_SILENT_HOST_SECS, 300)
    assert_equal(DEFAULT_CERT_WINDOW_SECS, 14 * 24 * 3600)

    var flags = AlertFlags()
    flags.alert_silent_host_secs = 60
    flags.alert_cert_window_secs = 7_200
    var set = flags.thresholds()
    assert_equal(set.silent_after, 60)
    assert_equal(set.cert_window_secs, 7_200)
    assert_equal(set.unhealthy_secs, 600)
    assert_equal(set.restarts, 5)
    assert_equal(set.cause_window_secs, 600)

    var expired_only = AlertFlags()
    expired_only.alert_cert_window_secs = 0
    assert_equal(expired_only.thresholds().cert_window_secs, 0)


# Proves: without the flags the service alerts are derived with 600 s of unhealth, more than 5 restarts in 10 minutes and a cause window
# of 600 s; `--alert-unhealthy-secs`, `--alert-restarts` and `--alert-cause-window-secs` set each threshold, and only its own; 0
# restarts (any restart is a crash loop) and a cause window of 0 s are taken.
# Catches: a default that is not the documented one, two values crossed on their way to the derivation.
def test_the_service_alert_flags_set_their_thresholds_and_default_to_600_s_5_restarts_and_600_s() raises:
    var default = AlertFlags().thresholds()
    assert_equal(default.unhealthy_secs, DEFAULT_UNHEALTHY_SECS)
    assert_equal(default.restarts, DEFAULT_RESTARTS)
    assert_equal(default.cause_window_secs, DEFAULT_CAUSE_WINDOW_SECS)

    var flags = AlertFlags()
    flags.alert_unhealthy_secs = 120
    flags.alert_restarts = 9
    flags.alert_cause_window_secs = 900
    var set = flags.thresholds()
    assert_equal(set.unhealthy_secs, 120)
    assert_equal(set.restarts, 9)
    assert_equal(set.cause_window_secs, 900)
    assert_equal(set.silent_after, 300)
    assert_equal(set.cert_window_secs, 1_209_600)

    var any = AlertFlags()
    any.alert_restarts = 0
    any.alert_cause_window_secs = 0
    assert_equal(any.thresholds().restarts, 0)
    assert_equal(any.thresholds().cause_window_secs, 0)


# Proves: the two flags the parser refuses at 0 are the silent-host and the unhealthy seconds, and the others are taken at 0.
# Catches: a zero silence that would call every host silent, a zero unhealth time that would raise every unhealthy beat, and a rule
# that refuses a flag the Rust takes at 0.
def test_only_the_silent_host_and_the_unhealthy_seconds_are_refused_at_zero() raises:
    var flags = AlertFlags()
    assert_false(flags.refused())
    flags.alert_cert_window_secs = 0
    flags.alert_restarts = 0
    flags.alert_cause_window_secs = 0
    assert_false(flags.refused())
    var silent = AlertFlags()
    silent.alert_silent_host_secs = 0
    assert_true(silent.refused())
    var unhealthy = AlertFlags()
    unhealthy.alert_unhealthy_secs = 0
    assert_true(unhealthy.refused())


# Proves: thresholds and flags print their values.
# Catches: a debug form that drops a field.
def test_thresholds_and_flags_print_their_values() raises:
    assert_equal(
        String(Thresholds()),
        "Thresholds(silent_after 300 s, cert_window 1209600 s, unhealthy 600 s, restarts 5, cause_window 600 s)",
    )
    assert_equal(
        String(AlertFlags()),
        "AlertFlags(silent_host 300 s, cert_window 1209600 s, unhealthy 600 s, restarts 5, cause_window 600 s)",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
