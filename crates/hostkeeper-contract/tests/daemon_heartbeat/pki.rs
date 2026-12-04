//! The certificates of the daemon tests and the pki directory of an enrolled daemon as
//! enrollment leaves it: a generation `gen-1` holding the host's certificate, its key and the CA
//! bundle, and `current` naming it.

use std::path::Path;

pub use hostkeeper_contract::pki::{Ca, Leaf};

/// The node id of the daemon's certificate.
pub const HOST: &str = "d1";

/// The name in the daemon config's `coordinator`, which the stand-in coordinator's certificate is
/// for. The name never reaches a resolver of the system: the daemon's lookup is the test's.
pub const COORDINATOR_NAME: &str = "coordinator.test";

/// A new test certificate authority.
pub fn ca() -> Ca {
    Ca::new("hostkeeper test ca").expect("a CA")
}

/// The certificate of the updater [`HOST`] on a host of role `daemon`, as the coordinator reads
/// one by default.
pub fn host_leaf(ca: &Ca) -> Leaf {
    ca.client(
        HOST,
        &[
            "urn:hostkeeper:role:updater",
            "urn:hostkeeper:host-role:daemon",
        ],
    )
    .expect("the host's certificate")
}

/// The stand-in coordinator's certificate: for [`COORDINATOR_NAME`], a server's only.
pub fn server(ca: &Ca) -> Leaf {
    ca.server(COORDINATOR_NAME)
        .expect("the coordinator's certificate")
}

/// Writes a complete generation of the pki directory `pki`, as enrollment leaves it: `leaf`'s
/// certificate and key and `ca`'s bundle in `gen-1`, and `current` naming it.
pub fn enroll(pki: &Path, leaf: &Leaf, ca: &Ca) {
    let generation = pki.join("gen-1");
    std::fs::create_dir_all(&generation).expect("a generation");
    std::fs::write(generation.join("cert.pem"), &leaf.cert_pem).expect("the certificate");
    std::fs::write(generation.join("key"), &leaf.key_der).expect("the key");
    std::fs::write(generation.join("ca.pem"), &ca.pem).expect("the CA bundle");
    std::os::unix::fs::symlink("gen-1", pki.join("current")).expect("current");
}
