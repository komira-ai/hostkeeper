//! The releases a test sets as a package's desired version: one entry of the installer
//! [`INSTALLER`] for each of `linux-x86_64` and `macos-arm64`, so every stand-in host of either
//! platform is ordered that entry, and the request that sets it.
//!
//! A service's manifest names a unit it runs and a hook; a config package's has a hook and no
//! unit and no health URL (it runs nothing, so it has nothing to report but that it is
//! installed).

use std::collections::BTreeMap;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;
use hostkeeper_proto::hostkeeper::release::v1::{
    Blob, Hook, InstallerBounds, Location, Manifest, StepBounds, Target, TargetList,
};

use super::daemon::INSTALLER;

/// The platforms a release lists an entry for, by the name a release uses.
pub const PLATFORMS: [&str; 2] = ["linux-x86_64", "macos-arm64"];

/// A digest of 64 lower-case hex characters, all `c`.
pub fn digest(c: char) -> String {
    c.to_string().repeat(64)
}

fn location(locator: &str) -> Location {
    Location {
        store: "github".to_owned(),
        locator: locator.to_owned(),
    }
}

/// The manifest of the package `package`: its hook, the units it runs (`run`; a config package
/// has none) and the bounds every installer but the archive needs. No health URL.
fn manifest(package: &str, run: Vec<String>) -> Manifest {
    Manifest {
        hook: Some(Hook {
            command: vec![format!("bin/{package}"), "update-hook".to_owned()],
            timeout_secs: Some(StepBounds {
                prepare: 0,
                cutover: 10,
                verify: 20,
                rollback: 30,
                cleanup: 40,
                uninstall: None,
            }),
            verify_deadline_secs: 50,
            ..Hook::default()
        }),
        run,
        min_hostkeeper: "0.4.0".to_owned(),
        installer_bounds: Some(InstallerBounds {
            stage_secs: 60,
            activate_secs: 120,
            remove_secs: 300,
        }),
        ..Manifest::default()
    }
}

/// The entry of [`INSTALLER`] for `package` whose artifact's digest is all `c`, with its
/// attestation, and the manifest `manifest`.
fn entry(package: &str, c: char, manifest: Manifest) -> Target {
    Target {
        installer: INSTALLER.to_owned(),
        locations: vec![location(&format!(
            "example-org/{package}/releases/download/v2.0/{package}-{INSTALLER}"
        ))],
        digest: digest(c),
        bytes: 40_000_000,
        attestation: Some(Blob {
            digest: digest('e'),
            bytes: 7311,
            locations: vec![location(&format!(
                "example-org/{package}/releases/download/v2.0/{package}.sigstore.json"
            ))],
        }),
        manifest: Some(manifest),
        ..Target::default()
    }
}

fn on_every_platform(entry: &Target) -> BTreeMap<String, TargetList> {
    PLATFORMS
        .iter()
        .map(|platform| {
            (
                (*platform).to_owned(),
                TargetList {
                    entries: vec![entry.clone()],
                },
            )
        })
        .collect()
}

/// The release of the service `package`: its artifact's digest is all `c` and its manifest names
/// the unit `<package>.service`.
pub fn service_release(package: &str, c: char) -> BTreeMap<String, TargetList> {
    on_every_platform(&entry(
        package,
        c,
        manifest(package, vec![format!("{package}.service")]),
    ))
}

/// The release of the config package `package`: its artifact's digest is all `c`, its manifest
/// has a hook, no unit to run and no health URL.
pub fn config_release(package: &str, c: char) -> BTreeMap<String, TargetList> {
    on_every_platform(&entry(package, c, manifest(package, Vec::new())))
}

/// A `SetDesired` of `package` at `version` with `targets`, in the host group `group` (empty:
/// every group that lists the package).
pub fn set_request(
    package: &str,
    version: &str,
    targets: BTreeMap<String, TargetList>,
    group: &str,
) -> proto::SetDesiredRequest {
    proto::SetDesiredRequest {
        service: package.to_owned(),
        desired: Some(proto::DesiredState {
            version: version.to_owned(),
            ..proto::DesiredState::default()
        }),
        targets,
        host_group: group.to_owned(),
        ..proto::SetDesiredRequest::default()
    }
}
