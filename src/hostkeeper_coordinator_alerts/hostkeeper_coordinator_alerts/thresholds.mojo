# =============================================================================
# thresholds.mojo -- the thresholds of the alerts that are a matter of time or of a count, and the flags of `serve` that set them.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_thresholds.rs: `Thresholds`, `AlertFlags` (`thresholds`) and the defaults of the five
# flags.
#
# Differences from the Rust: `silent_after` is whole seconds on the coordinator's clock (`Int`), not a `Duration`; the clap
# half of `AlertFlags` (the parser that refuses 0 for `--alert-silent-host-secs` and `--alert-unhealthy-secs`) is step H14's, and
# `AlertFlags.refused` says what it would refuse, for that step to use.
#
# Not here (step H14's): the command line.
# =============================================================================

comptime DEFAULT_SILENT_HOST_SECS: Int = 300
"""The default of `--alert-silent-host-secs`: twenty heartbeat intervals."""

comptime DEFAULT_CERT_WINDOW_SECS: UInt64 = 14 * 24 * 3600
"""The default of `--alert-cert-window-secs`: 14 days."""

comptime DEFAULT_UNHEALTHY_SECS: UInt64 = 600
"""The default of `--alert-unhealthy-secs`: 10 minutes."""

comptime DEFAULT_RESTARTS: UInt32 = 5
"""The default of `--alert-restarts`: more restarts than this in 10 minutes are a crash loop."""

comptime DEFAULT_CAUSE_WINDOW_SECS: UInt64 = 600
"""The default of `--alert-cause-window-secs`: 10 minutes."""


struct Thresholds(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The thresholds of the alerts that are a matter of time or of a count."""

    var silent_after: Int
    """A host whose last heartbeat is this old, in seconds, or older, is silent."""
    var cert_window_secs: UInt64
    """A certificate that expires within this many seconds is near its expiry."""
    var unhealthy_secs: UInt64
    """A service unhealthy for this many seconds, or more, is `service_unhealthy`."""
    var restarts: UInt32
    """A service whose units restarted more than this many times in 10 minutes is `service_crash_loop`."""
    var cause_window_secs: UInt64
    """How long before a host's boot a record of the boot before may be and still be the likely cause of a service alert of the
    boot, in seconds."""

    def __init__(out self):
        """The defaults."""
        self.silent_after = DEFAULT_SILENT_HOST_SECS
        self.cert_window_secs = DEFAULT_CERT_WINDOW_SECS
        self.unhealthy_secs = DEFAULT_UNHEALTHY_SECS
        self.restarts = DEFAULT_RESTARTS
        self.cause_window_secs = DEFAULT_CAUSE_WINDOW_SECS

    def __eq__(self, other: Self) -> Bool:
        return (
            self.silent_after == other.silent_after
            and self.cert_window_secs == other.cert_window_secs
            and self.unhealthy_secs == other.unhealthy_secs
            and self.restarts == other.restarts
            and self.cause_window_secs == other.cause_window_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the five values."""
        writer.write(
            "Thresholds(silent_after ", self.silent_after, " s, cert_window ", self.cert_window_secs,
            " s, unhealthy ", self.unhealthy_secs, " s, restarts ", self.restarts, ", cause_window ",
            self.cause_window_secs, " s)",
        )


struct AlertFlags(Copyable, Movable, Writable):
    """The flags of `serve` that set the thresholds of the alerts."""

    var alert_silent_host_secs: Int
    """How long a host the coordinator has heard from may go without a heartbeat before it is an alert (`silent_host`), in
    seconds."""
    var alert_cert_window_secs: UInt64
    """How long before the certificate the coordinator serves its hosts expires it is an alert (`cert_near_expiry`); 0 alerts
    only once it has expired."""
    var alert_unhealthy_secs: UInt64
    """How long a managed service of a host may be unhealthy before it is an alert (`service_unhealthy`); it is critical once it
    has been unhealthy for 30 minutes."""
    var alert_restarts: UInt32
    """How many restarts of a managed service's units in 10 minutes a host may report before more are an alert
    (`service_crash_loop`)."""
    var alert_cause_window_secs: UInt64
    """How long before a host's boot a hardware record of the boot before may be and still be named the likely cause of an
    unhealthy or crash-looping service of the boot."""

    def __init__(out self):
        """The defaults of the flags."""
        self.alert_silent_host_secs = DEFAULT_SILENT_HOST_SECS
        self.alert_cert_window_secs = DEFAULT_CERT_WINDOW_SECS
        self.alert_unhealthy_secs = DEFAULT_UNHEALTHY_SECS
        self.alert_restarts = DEFAULT_RESTARTS
        self.alert_cause_window_secs = DEFAULT_CAUSE_WINDOW_SECS

    def thresholds(self) -> Thresholds:
        """The thresholds these flags name."""
        var out = Thresholds()
        out.silent_after = self.alert_silent_host_secs
        out.cert_window_secs = self.alert_cert_window_secs
        out.unhealthy_secs = self.alert_unhealthy_secs
        out.restarts = self.alert_restarts
        out.cause_window_secs = self.alert_cause_window_secs
        return out^

    def refused(self) -> Bool:
        """Whether the Rust's parser refuses these flags: a silence or an unhealthy time of 0 (`range(1..)`)."""
        return self.alert_silent_host_secs == 0 or self.alert_unhealthy_secs == 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes the five values."""
        writer.write(
            "AlertFlags(silent_host ", self.alert_silent_host_secs, " s, cert_window ", self.alert_cert_window_secs,
            " s, unhealthy ", self.alert_unhealthy_secs, " s, restarts ", self.alert_restarts, ", cause_window ",
            self.alert_cause_window_secs, " s)",
        )
