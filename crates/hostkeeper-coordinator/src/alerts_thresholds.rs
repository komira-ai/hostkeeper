//! The thresholds of the alerts that are a matter of time or of a count ([`Thresholds`]), each a
//! flag of `serve` ([`AlertFlags`]) with its default here.

use std::time::Duration;

/// The default of `--alert-silent-host-secs`: twenty heartbeat intervals.
pub const DEFAULT_SILENT_HOST_SECS: u64 = 300;

/// The default of `--alert-cert-window-secs`: 14 days.
pub const DEFAULT_CERT_WINDOW_SECS: u64 = 14 * 24 * 3600;

/// The default of `--alert-unhealthy-secs`: 10 minutes.
pub const DEFAULT_UNHEALTHY_SECS: u64 = 600;

/// The default of `--alert-restarts`: more restarts than this in 10 minutes are a crash loop.
pub const DEFAULT_RESTARTS: u32 = 5;

/// The default of `--alert-cause-window-secs`: 10 minutes.
pub const DEFAULT_CAUSE_WINDOW_SECS: u64 = 600;

/// The thresholds of the alerts that are a matter of time or of a count.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Thresholds {
    /// A host whose last heartbeat is this old, or older, is silent.
    pub silent_after: Duration,
    /// A certificate that expires within this many seconds is near its expiry.
    pub cert_window_secs: u64,
    /// A service unhealthy for this many seconds, or more, is `service_unhealthy`.
    pub unhealthy_secs: u64,
    /// A service whose units restarted more than this many times in 10 minutes is
    /// `service_crash_loop`.
    pub restarts: u32,
    /// How long before a host's boot a record of the boot before may be and still be the likely
    /// cause of a service alert of the boot, in seconds ([`super::cause`]).
    pub cause_window_secs: u64,
}

impl Default for Thresholds {
    fn default() -> Self {
        Self {
            silent_after: Duration::from_secs(DEFAULT_SILENT_HOST_SECS),
            cert_window_secs: DEFAULT_CERT_WINDOW_SECS,
            unhealthy_secs: DEFAULT_UNHEALTHY_SECS,
            restarts: DEFAULT_RESTARTS,
            cause_window_secs: DEFAULT_CAUSE_WINDOW_SECS,
        }
    }
}

/// The flags of `serve` that set the thresholds of the alerts.
#[derive(Clone, Debug, clap::Args)]
pub struct AlertFlags {
    /// How long a host the coordinator has heard from may go without a heartbeat before it is an
    /// alert (`silent_host`), in seconds.
    #[arg(
        long,
        default_value_t = DEFAULT_SILENT_HOST_SECS,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub alert_silent_host_secs: u64,
    /// How long before the certificate the coordinator serves its hosts expires it is an alert
    /// (`cert_near_expiry`), in seconds; 0 alerts only once it has expired.
    #[arg(long, default_value_t = DEFAULT_CERT_WINDOW_SECS)]
    pub alert_cert_window_secs: u64,
    /// How long a managed service of a host may be unhealthy before it is an alert
    /// (`service_unhealthy`), in seconds; it is critical once it has been unhealthy for 30
    /// minutes.
    #[arg(
        long,
        default_value_t = DEFAULT_UNHEALTHY_SECS,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub alert_unhealthy_secs: u64,
    /// How many restarts of a managed service's units in 10 minutes a host may report before
    /// more are an alert (`service_crash_loop`).
    #[arg(long, default_value_t = DEFAULT_RESTARTS)]
    pub alert_restarts: u32,
    /// How long before a host's boot a hardware record of the boot before may be and still be
    /// named the likely cause of an unhealthy or crash-looping service of the boot, in seconds.
    #[arg(long, default_value_t = DEFAULT_CAUSE_WINDOW_SECS)]
    pub alert_cause_window_secs: u64,
}

impl AlertFlags {
    /// The thresholds these flags name.
    #[must_use]
    pub fn thresholds(&self) -> Thresholds {
        Thresholds {
            silent_after: Duration::from_secs(self.alert_silent_host_secs),
            cert_window_secs: self.alert_cert_window_secs,
            unhealthy_secs: self.alert_unhealthy_secs,
            restarts: self.alert_restarts,
            cause_window_secs: self.alert_cause_window_secs,
        }
    }
}
