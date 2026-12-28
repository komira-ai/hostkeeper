//! The rows the Mojo port of the coordinator's enrollment (`src/hostkeeper_coordinator_enrollment`, its
//! test `test_rust_enrolled_host`) reads and writes in its tests: what the enrollment tables hold after one
//! fixed enrollment, as the SQL that puts it back, in `tests/fixtures/enrollment_rows/rows.sql` (the
//! golden). The README of that directory says what each file is.
//!
//! The sequence runs on a fresh database through the Rust [`Enrollment`] over [`PgRecords`], at the fixed
//! clock [`NOW`], with the CA of `crates/hostkeeper-enrollment/tests/fixtures/ca` and the fixture host key
//! and CSR: `Enroll` (machine `machine-1`), `Approve` as host `web-1` (role `web`, service `api`, approver
//! `alice`, reason `new rack`), then a signed `Poll`, which issues the certificate.
//!
//! The golden is [`DUMP`], which the server itself writes: one query for each table, each row one
//! statement, the rows of a table in the byte order of their statements, the certificate's bytes last in
//! its row. The Mojo test runs the same texts on its own server. An ECDSA signature is random, so the
//! certificate's value differs from one signing to the next: the comparison masks it on both sides
//! ([`masked`]); the golden's certificate is held to the CA and the host key by its own test.
//!
//! The golden is read at run time, from the crate's directory: when it is missing the first test prints
//! what to put in its place.

use std::path::PathBuf;
use std::sync::Arc;

use hostkeeper_enrollment::ca::{Ca, CaFiles, P256Key, Signer};
use hostkeeper_enrollment::enroll::EnrollmentStore;
use hostkeeper_enrollment::fs::RealFs;
use hostkeeper_enrollment::names::HostId;
use hostkeeper_proto::hostkeeper::agent::v1::{
    Claims, CoordinatorRefusal, EnrollRequest, PollState, RenewRequest,
};
use hostkeeper_proto::hostkeeper::operator::v1::ApproveRequest;
use hostkeeper_testkit::Scratch;
use rcgen::{KeyPair, PublicKeyData};
use x509_parser::prelude::{FromDer, X509Certificate};

use super::{TestDatabase, with_session};
use crate::enrollment::tests::support::{FixedClock, HostKey, NOW, SERVER_NAME, signed_poll};
use crate::enrollment::{Enrollment, RpcError, ServerFile, os_random};
use crate::store::postgres::migrate;
use crate::store::postgres::{PgRecords, Postgres};
use crate::testutil::scratch;

/// The dump, one query for each table, each row one statement. The Mojo test runs these texts.
const DUMP: [&str; 7] = [
    "SELECT s FROM (SELECT format('INSERT INTO enrollment_requests (request_id, \
     state, expired_unix, expired_after_secs, posted_unix, round, serial, \
     renewal_of, image, csr_der, spki_der, mac_nonce_presented, machine_id, \
     dmi_serial, dmi_product_uuid, addresses, mac_serial, mac_platform_uuid, \
     bmc_mac, approved_host_id, approved_role, approved_services, \
     approved_replace, approver, approved_unix, approved_reason, \
     approved_mac_nonce) VALUES (%L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, \
     %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L, %L);', \
     request_id, state, expired_unix, expired_after_secs, posted_unix, round, \
     serial, renewal_of, image, csr_der, spki_der, mac_nonce_presented, \
     machine_id, dmi_serial, dmi_product_uuid, addresses, mac_serial, \
     mac_platform_uuid, bmc_mac, approved_host_id, approved_role, \
     approved_services, approved_replace, approver, approved_unix, \
     approved_reason, approved_mac_nonce) AS s FROM enrollment_requests) AS q \
     ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO enrollment_issued (request_id, \
     round, serial, host_id, not_after, certificate_der) VALUES (%L, %L, %L, \
     %L, %L, %L);', request_id, round, serial, host_id, not_after, \
     certificate_der) AS s FROM enrollment_issued) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO enrollment_hosts (host_id, \
     key_hash, machine_id, role, services, duplicate, first_heartbeat_unix) \
     VALUES (%L, %L, %L, %L, %L, %L, %L);', host_id, key_hash, machine_id, \
     role, services, duplicate, first_heartbeat_unix) AS s FROM \
     enrollment_hosts) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO enrollment_host_running (host_id, \
     running) VALUES (%L, %L);', host_id, running) AS s FROM \
     enrollment_host_running) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO enrollment_deny (host_id, state, \
     cleared_by) VALUES (%L, %L, %L);', host_id, state, cleared_by) AS s FROM \
     enrollment_deny) AS q ORDER BY s COLLATE ucs_basic",
    "SELECT s FROM (SELECT format('UPDATE enrollment_serial SET next = %L WHERE \
     singleton;', next) AS s FROM enrollment_serial) AS q ORDER BY s COLLATE \
     ucs_basic",
    "SELECT s FROM (SELECT format('INSERT INTO mac_nonces (nonce_sha256, serial, \
     issued_unix, consumed_by, request_id) VALUES (%L, %L, %L, %L, %L);', \
     nonce_sha256, serial, issued_unix, consumed_by, request_id) AS s FROM \
     mac_nonces) AS q ORDER BY s COLLATE ucs_basic",
];

/// What stands where the certificate's value stood when the dump is compared.
const MASK: &str = "'<certificate>');";

/// The directory of the fixtures of this golden.
fn rows_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/enrollment_rows")
}

/// The CA fixture's directory.
fn ca_dir() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../hostkeeper-enrollment/tests/fixtures/ca")
}

/// The golden, or `None` when the file is missing.
fn golden() -> Option<String> {
    std::fs::read_to_string(rows_dir().join("rows.sql")).ok()
}

/// The golden, which a test that needs it fails without, saying where it comes from.
fn golden_or_fail() -> String {
    golden().expect(
        "tests/fixtures/enrollment_rows/rows.sql is missing: run the test \
         the_enrollment_rows_are_what_the_rust_coordinator_writes, which prints what to put there",
    )
}

/// `dump` with the value of the issued row's certificate (its last column) replaced by [`MASK`].
fn masked(dump: &str) -> String {
    let mut out = String::new();
    for line in dump.lines() {
        match line.strip_prefix("INSERT INTO enrollment_issued ") {
            Some(_) => {
                let at = line.rfind(", '").map_or(line.len(), |i| i + 2);
                out.push_str(&line[..at]);
                out.push_str(MASK);
            }
            None => out.push_str(line),
        }
        out.push('\n');
    }
    out
}

/// What the enrollment tables of `db` hold, as the SQL that puts it back.
fn dump(db: &TestDatabase) -> String {
    let mut text = String::new();
    for query in DUMP {
        for row in db.rows(query) {
            text.push_str(row[0].as_deref().unwrap_or_default());
            text.push('\n');
        }
    }
    text
}

/// The bytes of a hex text.
fn unhex(text: &str) -> Vec<u8> {
    (0..text.len() / 2)
        .map(|i| u8::from_str_radix(&text[2 * i..2 * i + 2], 16).expect("hex digits"))
        .collect()
}

/// The fixture host's key.
fn host_key() -> HostKey {
    let der = std::fs::read(rows_dir().join("host.key")).expect("the host key");
    HostKey {
        pair: KeyPair::try_from(der.as_slice()).expect("a PKCS#8 key"),
    }
}

/// The fixture host's SubjectPublicKeyInfo, DER.
fn host_spki() -> Vec<u8> {
    host_key().pair.subject_public_key_info()
}

/// The fixture host's CSR for `host:pending`.
fn host_csr() -> Vec<u8> {
    std::fs::read(rows_dir().join("host-csr.der")).expect("the host's CSR")
}

/// An enrollment over the records of `db`, with the CA fixture, its clock set by the test.
struct Rig {
    enrollment: Enrollment,
    clock: Arc<FixedClock>,
    ca: Ca,
    store: Postgres,
    _dir: Scratch,
}

impl Rig {
    fn over(db: &TestDatabase, name: &str) -> Rig {
        let dir = scratch(name);
        let key = dir.path().join("ca.key");
        let certificate = dir.path().join("ca.key.cert");
        std::fs::copy(ca_dir().join("ca.key"), &key).expect("the CA key is copied");
        std::fs::copy(ca_dir().join("ca.cert"), &certificate)
            .expect("the CA certificate is copied");
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&key, std::fs::Permissions::from_mode(0o600))
                .expect("the key's mode");
            std::fs::set_permissions(&certificate, std::fs::Permissions::from_mode(0o644))
                .expect("the certificate's mode");
        }
        let clock = FixedClock::at(NOW);
        let files = CaFiles {
            key: &key,
            certificate: &certificate,
        };
        let open = || {
            Ca::open(&RealFs, files, Arc::<FixedClock>::clone(&clock))
                .expect("the CA fixture opens")
        };
        let (store, _) = db.open("enrollment-golden").expect("the store opens");
        let records = Arc::new(PgRecords::over(&store));
        // The server certificate file is never written: the sequence leaves the serial counter to the
        // host's certificate alone.
        let server = ServerFile::new(
            Arc::new(RealFs),
            &dir.path().join("server.pem"),
            &[SERVER_NAME.to_owned()],
            &[],
        )
        .expect("a server file");
        let held = open();
        let ca = open();
        let enrollment = Enrollment::new(
            EnrollmentStore::new(records),
            held,
            server,
            NOW,
            Arc::<FixedClock>::clone(&clock),
            os_random(),
        );
        Rig {
            enrollment,
            clock,
            ca,
            store,
            _dir: dir,
        }
    }

    /// The fixed sequence: `Enroll`, `Approve` and a signed `Poll`. The certificate it issued, DER.
    fn sequence(&self, key: &HostKey) -> Vec<u8> {
        let id = key.key_hash().to_hex();
        self.enrollment
            .enroll(EnrollRequest {
                csr_der: host_csr(),
                claims: Some(Claims {
                    machine_id: "machine-1".to_owned(),
                    ..Claims::default()
                }),
                image: "hostkeeper-image-1".to_owned(),
                ..EnrollRequest::default()
            })
            .expect("enrolled");
        self.enrollment
            .approve(
                "alice",
                ApproveRequest {
                    request_id: id.clone(),
                    key_sha256: id,
                    host_id: "web-1".to_owned(),
                    role: "web".to_owned(),
                    services: vec!["api".to_owned()],
                    replace: false,
                    reason: "new rack".to_owned(),
                    host_group: String::new(),
                    ..Default::default()
                },
                &|_: &str| true,
                &[],
            )
            .expect("approved");
        let issued = signed_poll(&self.enrollment, key, key).expect("polled");
        assert_eq!(issued.state, PollState::Issued as i32);
        issued.certificate_der
    }
}

/// A migrated database holding the golden's rows.
fn loaded() -> TestDatabase {
    let golden = golden_or_fail();
    let db = TestDatabase::new();
    with_session(&db, |session| {
        let all = migrate::checked(&migrate::SHIPPED).expect("the shipped migrations");
        migrate::apply(session, &all).expect("the database migrates");
    });
    db.run(&golden).expect("the golden rows load");
    db
}

/// The certificate of the loaded golden, DER, read from its `enrollment_issued` row.
fn golden_certificate(db: &TestDatabase) -> Vec<u8> {
    let rows = db.rows("SELECT encode(certificate_der, 'hex') FROM enrollment_issued");
    assert_eq!(rows.len(), 1, "the golden issued one certificate");
    unhex(rows[0][0].as_deref().expect("a certificate"))
}

/// The number the loaded database's serial counter holds.
fn counter(db: &TestDatabase) -> u64 {
    db.rows("SELECT next FROM enrollment_serial")[0][0]
        .as_deref()
        .and_then(|next| next.parse().ok())
        .expect("a counter")
}

/// The serial of the certificate `der`.
fn serial_of(der: &[u8]) -> u64 {
    let (_, certificate) = X509Certificate::from_der(der).expect("a certificate");
    let bytes = certificate.tbs_certificate.raw_serial();
    assert!(bytes.len() <= 9, "a small serial");
    bytes
        .iter()
        .fold(0_u64, |serial, byte| (serial << 8) | u64::from(*byte))
}

// Proves: the fixed sequence (Enroll, Approve as web-1, a signed Poll) on a fresh database through the
// Rust coordinator's Enrollment over PgRecords leaves the rows of tests/fixtures/enrollment_rows/rows.sql,
// but for the certificate's bytes (random per signing), which are masked on both sides.
// Catches: a change of the rows the Rust coordinator writes for an enrollment (a column's text, a state, a
// serial, the counter) that leaves the golden behind; the Mojo coordinator reads the golden and writes rows
// that must dump as it, so the golden must be replaced in the same change.
#[test]
fn the_enrollment_rows_are_what_the_rust_coordinator_writes() {
    let db = TestDatabase::new();
    let rig = Rig::over(&db, "enrollment-golden-writes");
    rig.sequence(&host_key());
    rig.store.stop();
    let got = dump(&db);
    let golden = golden();
    let same = golden
        .as_deref()
        .is_some_and(|golden| masked(golden) == masked(&got));
    assert!(
        same,
        "tests/fixtures/enrollment_rows/rows.sql is {}.\n\
         golden:\n{}\nwritten (put this in its place):\n{got}",
        if golden.is_some() {
            "not what the coordinator writes"
        } else {
            "missing"
        },
        golden.unwrap_or_default()
    );
}

// Proves: the certificate of the golden verifies under the CA fixture, certifies the fixture host's key
// and names the host web-1, and its serial is the one the golden's counter passed.
// Catches: a golden whose certificate was signed by another CA, certifies another key or names another
// host, which the Mojo test would then take as the host the Rust coordinator enrolled.
#[test]
fn the_golden_certificate_is_the_rust_cas_for_the_host_key() {
    let db = loaded();
    let der = golden_certificate(&db);
    let rig = Rig::over(&db, "enrollment-golden-certificate");
    let certified = rig
        .ca
        .bundle()
        .host_certificate(&der)
        .expect("the CA fixture signed the golden's certificate");
    assert_eq!(
        certified.host_id,
        HostId::parse("web-1").expect("a host id")
    );
    let spki = host_spki();
    assert_eq!(
        certified.key,
        P256Key::from_spki(&spki).expect("a P-256 key")
    );
    assert_eq!(
        counter(&db),
        serial_of(&der) + 1,
        "the counter is past the certificate's serial"
    );
    rig.store.stop();
}

// Proves: the golden's rows, loaded into a migrated database, dump as the golden and let the Rust
// Enrollment renew the host: Renew with the golden's certificate as the peer and the fixture CSR gives a
// new certificate for web-1 and the same key, whose serial is the counter's, which moves on by one; a CSR
// of another key is refused renewal_not_allowed and takes no serial.
// Catches: a reader of the Rust coordinator that no longer reads the rows it wrote as an enrolled host (a
// column read as another type), a renewal that takes no serial from the counter, and one for another key.
#[test]
fn the_golden_rows_renew_in_the_rust_coordinator() {
    let db = loaded();
    assert_eq!(
        masked(&dump(&db)),
        masked(&golden_or_fail()),
        "the loaded rows dump as the golden"
    );
    let old = golden_certificate(&db);
    let rig = Rig::over(&db, "enrollment-golden-renews");
    rig.clock.set(NOW + 3_600);
    let before = counter(&db);

    let renewed = rig
        .enrollment
        .renew(
            Some(old.as_slice()),
            RenewRequest {
                csr_der: host_csr(),
            },
        )
        .expect("the golden's host renews");
    let certified = rig
        .ca
        .bundle()
        .host_certificate(&renewed.certificate_der)
        .expect("the new certificate is the CA's");
    assert_eq!(
        certified.host_id,
        HostId::parse("web-1").expect("a host id")
    );
    let spki = host_spki();
    assert_eq!(
        certified.key,
        P256Key::from_spki(&spki).expect("a P-256 key")
    );
    assert_eq!(serial_of(&renewed.certificate_der), before);
    assert_eq!(counter(&db), before + 1, "the counter moved on by one");
    assert_ne!(renewed.certificate_der, old);

    let other = HostKey::new();
    assert_eq!(
        rig.enrollment.renew(
            Some(old.as_slice()),
            RenewRequest {
                csr_der: other.csr()
            }
        ),
        Err(RpcError::Refused(CoordinatorRefusal::RenewalNotAllowed))
    );
    assert_eq!(
        counter(&db),
        before + 1,
        "a refused renewal takes no serial"
    );
    rig.store.stop();
}
