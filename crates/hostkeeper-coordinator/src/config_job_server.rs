//! The flags of the alert `host_refuses_jobs`: `--job-server-metrics-url`, the job server's
//! metrics the coordinator reads ([`crate::job_server`]), and `--alert-refuses-jobs-secs`, how long
//! a host may refuse the jobs that wait for it before it is an alert ([`crate::placements`]).

use std::time::Duration;

use clap::Args;

use crate::job_server::MetricsUrl;
use crate::placements::DEFAULT_REFUSES_JOBS_SECS;

/// The flags of the job server's metrics and of the alert read from them.
#[derive(Clone, Debug, Args)]
pub struct JobServerFlags {
    /// The `http://` address of the job server's metrics (its `--metrics-listen`, path `/metrics`;
    /// plain HTTP on a private address, with no token), which the coordinator reads every 60
    /// seconds for the alert `host_refuses_jobs`. Empty, the default, reads nothing and never
    /// raises that alert. An address that is not `http://`, or that names a user, a query or a
    /// fragment, is refused at start.
    #[arg(long, value_name = "URL", default_value = "", value_parser = metrics_url_text)]
    pub job_server_metrics_url: String,
    /// How long a host the coordinator has heard from may take no job while the job server
    /// refuses it jobs that wait for it, with nothing booked on it, before it is an alert
    /// (`host_refuses_jobs`), in seconds; at least 1.
    #[arg(
        long,
        value_name = "SECS",
        default_value_t = DEFAULT_REFUSES_JOBS_SECS,
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    pub alert_refuses_jobs_secs: u64,
}

impl JobServerFlags {
    /// The address of the job server's metrics: none when the flag is empty.
    pub(crate) fn metrics(&self) -> Option<MetricsUrl> {
        MetricsUrl::parse(&self.job_server_metrics_url).ok()
    }

    /// How long a host's refusals must last before they are an alert.
    pub(crate) fn window(&self) -> Duration {
        Duration::from_secs(self.alert_refuses_jobs_secs)
    }
}

/// `text` of `--job-server-metrics-url`: empty, or an `http://` address.
fn metrics_url_text(text: &str) -> Result<String, String> {
    if !text.is_empty() {
        MetricsUrl::parse(text).map_err(|why| why.to_string())?;
    }
    Ok(text.to_owned())
}

#[cfg(test)]
#[path = "config_job_server_tests.rs"]
mod tests;
