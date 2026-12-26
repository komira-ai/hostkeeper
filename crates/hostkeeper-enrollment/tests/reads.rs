//! What the coordinator's heartbeat and renewal paths read of the CA and the store: the host a
//! presented certificate names, only when this CA signed it as a host's client certificate; and
//! the role an approved host was given; and the CA fixtures of `fixtures/ca`, which the Mojo port
//! reads, held to what this crate writes.

mod support;

use std::sync::Arc;

use hostkeeper_enrollment::ca::{
    CA_VALIDITY_SECS, Ca, CaBundle, CaFiles, HOST_VALIDITY_SECS, HostCertificate,
    SERVER_VALIDITY_CAP_SECS, ServerNames, Signer, check_request,
};
use hostkeeper_enrollment::enroll::{EnrollmentStore, StoreError};
use hostkeeper_enrollment::fs::RealFs;
use hostkeeper_enrollment::names::Role;
use support::{FixedClock, HostKey, NOW, TestCa, decision, files, host_id, request, scratch};

/// Catches a certificate read as a host's when another CA signed it, when it is the
/// coordinator's server certificate, when it is not a certificate, or when the bundle is not a
/// CA certificate; and a host certificate of this CA read with the wrong host or key.
#[test]
fn a_host_certificate_is_read_back_only_when_this_ca_signed_it() {
    let ca = TestCa::new("reads-ca");
    let other = TestCa::new("reads-other-ca");
    let key = HostKey::new();
    let host = ca
        .ca
        .issue_host(&host_id("web-1"), &key.p256(), HOST_VALIDITY_SECS, 7)
        .expect("a host certificate");
    let bundle = ca.ca.bundle();
    assert_eq!(
        bundle.host_certificate(&host.der),
        Some(HostCertificate {
            host_id: host_id("web-1"),
            key: key.p256(),
        })
    );

    let foreign = other
        .ca
        .issue_host(&host_id("web-1"), &key.p256(), HOST_VALIDITY_SECS, 7)
        .expect("another CA's host certificate");
    assert_eq!(bundle.host_certificate(&foreign.der), None);

    let server = ca
        .ca
        .issue_server(
            &key.p256(),
            ServerNames {
                dns: &["coordinator.example".to_owned()],
                ips: &[],
            },
            3600,
            8,
        )
        .expect("a server certificate");
    assert_eq!(bundle.host_certificate(&server.der), None);
    assert_eq!(bundle.host_certificate(b"not a certificate"), None);

    let not_a_ca = CaBundle::of(b"not a certificate".to_vec());
    assert_eq!(not_a_ca.host_certificate(&host.der), None);
}

/// Catches the role of an approved host not read back, a host id never approved read as one,
/// and a host file whose role is outside the grammar read as valid.
#[test]
fn an_approved_host_has_its_role_and_a_broken_role_is_refused() {
    let dir = scratch("reads-role");
    let store = EnrollmentStore::open(Arc::new(RealFs), dir.path()).expect("open");
    let key = HostKey::new();
    let posted = store.post(request(&key, "machine-1"), 1).expect("post");
    store
        .approve(
            &posted.request_id,
            &key.key_hash(),
            &decision("web-1", false),
        )
        .expect("approve");
    assert_eq!(
        store.host_role(&host_id("web-1")).expect("read"),
        Some(Role::parse("web").expect("a role"))
    );
    assert_eq!(store.host_role(&host_id("web-2")).expect("read"), None);

    // A later `role` (field 5) that is not a role: the last one read wins.
    let path = dir.path().join("hosts/web-1.pb");
    let mut bytes = std::fs::read(&path).expect("the host file");
    bytes.extend_from_slice(&[0x2a, 0x08]);
    bytes.extend_from_slice(b"Bad_Role");
    std::fs::write(&path, bytes).expect("write");
    let refused = store.host_role(&host_id("web-1")).expect_err("a bad role");
    assert!(matches!(refused, StoreError::Corrupt { .. }), "{refused}");
}

/// The CA fixture of `fixtures/ca`, which the Mojo port reads (its README): the key, the
/// certificate, and the paths they were copied to in `dir`, with the modes `Ca::init` gives them.
fn fixture_ca(dir: &std::path::Path) -> CaFiles<'static> {
    use std::os::unix::fs::PermissionsExt as _;
    let paths = files(dir);
    for (path, bytes, mode) in [
        (paths.key, &include_bytes!("fixtures/ca/ca.key")[..], 0o600),
        (
            paths.certificate,
            &include_bytes!("fixtures/ca/ca.cert")[..],
            0o644,
        ),
    ] {
        std::fs::write(path, bytes).expect("write a fixture");
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(mode)).expect("its mode");
    }
    paths
}

/// The TBSCertificate of `der`, the part a signature covers.
fn tbs(der: &[u8]) -> Vec<u8> {
    x509_parser::parse_x509_certificate(der)
        .expect("a certificate")
        .1
        .tbs_certificate
        .as_ref()
        .to_vec()
}

/// Catches the CA fixture the Mojo port loads drifting from what this crate writes: the key file
/// is the PKCS#8 bytes `Ca::init` writes for its key, the pair opens with `Ca::open`, and the
/// certificate has the CA profile of a certificate `Ca::init` makes now (the same subject, issuer,
/// serial, validity from the clock, and extensions in the same order with the same criticality;
/// the key identifier is the key's own).
#[test]
fn the_ca_fixture_is_what_ca_init_writes() {
    let dir = scratch("reads-fixture-ca");
    let paths = fixture_ca(dir.path());
    let key = include_bytes!("fixtures/ca/ca.key");
    let reread = rcgen::KeyPair::try_from(&key[..]).expect("a PKCS#8 key");
    assert_eq!(reread.serialize_der(), key.to_vec());
    let opened = Ca::open(&RealFs, paths, FixedClock::at(NOW)).expect("the fixture opens");
    assert_eq!(
        opened.bundle().certificate_der(),
        &include_bytes!("fixtures/ca/ca.cert")[..]
    );
    let made = TestCa::new("reads-fixture-made");
    let fixture = x509_parser::parse_x509_certificate(opened.bundle().certificate_der())
        .expect("a certificate")
        .1;
    let fresh = x509_parser::parse_x509_certificate(made.ca.bundle().certificate_der())
        .expect("a certificate")
        .1;
    assert_eq!(fixture.subject().as_raw(), fresh.subject().as_raw());
    assert_eq!(fixture.issuer().as_raw(), fresh.issuer().as_raw());
    assert_eq!(fixture.raw_serial(), fresh.raw_serial());
    assert_eq!(fixture.validity(), fresh.validity());
    assert_eq!(
        fixture.validity().not_after.timestamp() - fixture.validity().not_before.timestamp(),
        i64::try_from(CA_VALIDITY_SECS).expect("fits")
    );
    let shape = |cert: &x509_parser::certificate::X509Certificate<'_>| {
        cert.extensions()
            .iter()
            .map(|e| (e.oid.to_id_string(), e.critical))
            .collect::<Vec<_>>()
    };
    assert_eq!(shape(&fixture), shape(&fresh));
}

/// Catches the certificates the Mojo port compares its own with drifting from what this crate
/// issues: the CA fixture, at the fixtures' time, issues for the same inputs a host certificate
/// and a server certificate whose signed part equals each fixture's byte for byte (only the
/// signature, which is randomized, differs).
#[test]
fn the_issued_fixtures_are_what_the_ca_issues_for_their_inputs() {
    let dir = scratch("reads-fixture-issued");
    let ca = Ca::open(&RealFs, fixture_ca(dir.path()), FixedClock::at(NOW)).expect("opens");
    let verified = check_request(include_bytes!("fixtures/v1/p256-csr.der")).expect("a request");
    let host = ca
        .issue_host(&host_id("web-1"), verified.key(), HOST_VALIDITY_SECS, 7)
        .expect("a host certificate");
    assert_eq!(
        tbs(&host.der),
        tbs(include_bytes!("fixtures/ca/host-web-1.cert"))
    );
    let dns = [
        "coordinator.example".to_owned(),
        "hostkeeper.example".to_owned(),
    ];
    let server = ca
        .issue_server(
            verified.key(),
            ServerNames {
                dns: &dns,
                ips: &[],
            },
            SERVER_VALIDITY_CAP_SECS,
            8,
        )
        .expect("a server certificate");
    assert_eq!(
        tbs(&server.der),
        tbs(include_bytes!("fixtures/ca/server.cert"))
    );
    let read = ca
        .bundle()
        .host_certificate(include_bytes!("fixtures/ca/host-web-1.cert"))
        .expect("the host certificate reads back");
    assert_eq!(read.host_id, host_id("web-1"));
    assert_eq!(read.key, verified.key().clone());
}
