//! `Manifest.readiness`: its bounds, its dependence on a health URL, and the policy read from it.

use std::num::{NonZeroU32, NonZeroU64};

use hostkeeper_proto::hostkeeper::release::v1::{Manifest, Readiness};
use hostkeeper_release::manifest::{self, ManifestError};
use hostkeeper_release::readiness::{ReadinessPolicy, readiness_of};

use crate::support::{LINUX, placed_manifest, web};

fn with(after: u64, max: Option<u32>) -> Manifest {
    Manifest {
        readiness: Some(Readiness {
            restart_after_secs: after,
            max_restarts_per_hour: max,
        }),
        ..placed_manifest()
    }
}

fn check(manifest: &Manifest) -> Result<(), ManifestError> {
    manifest::check(&web(), LINUX, manifest)
}

/// A manifest without `readiness` passes and has no policy.
#[test]
fn a_manifest_without_readiness_passes_and_asks_no_restart() {
    let manifest = placed_manifest();
    assert_eq!(check(&manifest), Ok(()));
    assert_eq!(readiness_of(&manifest), None);
}

/// `restart_after_secs` takes 60 and 3600 and refuses 59 and 3601, with the value in the message.
#[test]
fn restart_after_secs_takes_60_to_3600_and_refuses_the_values_beside_them() {
    for ok in [60, 3600] {
        assert_eq!(check(&with(ok, None)), Ok(()), "{ok}");
    }
    for bad in [0, 59, 3601] {
        let err = check(&with(bad, None)).expect_err("refused");
        assert_eq!(err, ManifestError::ReadinessRestartAfter(bad));
        assert_eq!(
            err.to_string(),
            format!("readiness.restart_after_secs is {bad}, not 60 to 3600")
        );
    }
}

/// `max_restarts_per_hour` takes 1 and 12 and refuses 0 and 13, with the value in the message.
#[test]
fn max_restarts_per_hour_takes_1_to_12_and_refuses_the_values_beside_them() {
    for ok in [1, 12] {
        assert_eq!(check(&with(300, Some(ok))), Ok(()), "{ok}");
    }
    for bad in [0, 13] {
        let err = check(&with(300, Some(bad))).expect_err("refused");
        assert_eq!(err, ManifestError::ReadinessMaxRestarts(bad));
        assert_eq!(
            err.to_string(),
            format!("readiness.max_restarts_per_hour is {bad}, not 1 to 12")
        );
    }
}

/// A readiness without a `health_url` is refused, before its bounds are read.
#[test]
fn readiness_without_a_health_url_is_refused() {
    let mut manifest = with(300, None);
    manifest.health_url = None;
    let err = check(&manifest).expect_err("refused");
    assert_eq!(err, ManifestError::ReadinessWithoutHealthUrl);
    assert_eq!(
        err.to_string(),
        "readiness needs a health_url; the restart is decided by it"
    );
    manifest.readiness = Some(Readiness {
        restart_after_secs: 1,
        max_restarts_per_hour: None,
    });
    assert_eq!(
        check(&manifest),
        Err(ManifestError::ReadinessWithoutHealthUrl)
    );
}

/// The policy takes 3 restarts an hour when the manifest gives none, and the given number
/// otherwise.
#[test]
fn the_policy_applies_the_default_of_3_restarts_an_hour() {
    assert_eq!(
        readiness_of(&with(300, None)),
        Some(ReadinessPolicy {
            restart_after_secs: NonZeroU64::new(300).expect("non-zero"),
            max_per_hour: NonZeroU32::new(3).expect("non-zero"),
        })
    );
    assert_eq!(
        readiness_of(&with(60, Some(12))),
        Some(ReadinessPolicy {
            restart_after_secs: NonZeroU64::new(60).expect("non-zero"),
            max_per_hour: NonZeroU32::new(12).expect("non-zero"),
        })
    );
}

/// A zero a manifest check would refuse gives no policy, so a caller never restarts on it.
#[test]
fn a_zero_bound_gives_no_policy() {
    assert_eq!(readiness_of(&with(0, None)), None);
    assert_eq!(readiness_of(&with(300, Some(0))), None);
}
