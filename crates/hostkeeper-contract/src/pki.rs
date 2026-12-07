//! The certificates the tests make at run time: a certificate authority, the server certificate
//! of a listener (the coordinator under test's private listener, or the stand-in coordinator's),
//! and a client certificate for a name with the URIs a role is read from.

use rcgen::{
    BasicConstraints, CertificateParams, CertifiedIssuer, DistinguishedName, DnType,
    ExtendedKeyUsagePurpose, IsCa, KeyPair, KeyUsagePurpose, SanType,
};
use sha2::{Digest, Sha256};

/// Why no certificate was made.
#[derive(Debug, thiserror::Error)]
pub enum PkiError {
    /// rcgen refused the parameters (a name that is not IA5, say) or could not make a key.
    #[error("cannot make a test certificate: {0}")]
    Rcgen(#[from] rcgen::Error),
}

/// A certificate authority made at run time.
pub struct Ca {
    issuer: CertifiedIssuer<'static, KeyPair>,
    /// Its certificate, DER.
    pub der: Vec<u8>,
    /// Its certificate, PEM.
    pub pem: String,
}

/// A certificate of a [`Ca`] and the key it was issued for: both PEM, and the key as PKCS#8 DER
/// (what enrollment writes into a generation of a daemon's pki directory).
pub struct Leaf {
    /// The certificate, PEM.
    pub cert_pem: String,
    /// Its private key, PKCS#8 PEM.
    pub key_pem: String,
    /// Its private key, PKCS#8 DER.
    pub key_der: Vec<u8>,
}

fn named(common_name: &str) -> DistinguishedName {
    let mut name = DistinguishedName::new();
    name.push(DnType::CommonName, common_name);
    name
}

impl Ca {
    /// A new authority called `common_name`.
    pub fn new(common_name: &str) -> Result<Ca, PkiError> {
        let mut params = CertificateParams::new(Vec::<String>::new())?;
        params.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        params.distinguished_name = named(common_name);
        params.key_usages = vec![
            KeyUsagePurpose::KeyCertSign,
            KeyUsagePurpose::DigitalSignature,
        ];
        let issuer = CertifiedIssuer::self_signed(params, KeyPair::generate()?)?;
        Ok(Ca {
            der: issuer.der().to_vec(),
            pem: issuer.pem(),
            issuer,
        })
    }

    /// The SHA-256 of its certificate in lower-case hex, as a daemon's config pins it.
    pub fn sha256_hex(&self) -> String {
        Sha256::digest(&self.der)
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect()
    }

    /// A server's certificate for the DNS name `name`.
    pub fn server(&self, name: &str) -> Result<Leaf, PkiError> {
        let names = vec![SanType::DnsName(name.try_into()?)];
        self.leaf("coordinator", names, ExtendedKeyUsagePurpose::ServerAuth)
    }

    /// A client's certificate for the DNS name `name` (also its common name) carrying the URIs
    /// `uris`, such as a host's role and host role.
    pub fn client(&self, name: &str, uris: &[&str]) -> Result<Leaf, PkiError> {
        let mut names = Vec::with_capacity(uris.len() + 1);
        for uri in uris {
            names.push(SanType::URI((*uri).try_into()?));
        }
        names.push(SanType::DnsName(name.try_into()?));
        self.leaf(name, names, ExtendedKeyUsagePurpose::ClientAuth)
    }

    fn leaf(
        &self,
        common_name: &str,
        names: Vec<SanType>,
        usage: ExtendedKeyUsagePurpose,
    ) -> Result<Leaf, PkiError> {
        let mut params = CertificateParams::new(Vec::<String>::new())?;
        params.distinguished_name = named(common_name);
        params.subject_alt_names = names;
        params.extended_key_usages = vec![usage];
        // rcgen's default: a P-256 key, the only kind a daemon's pki directory holds.
        let key = KeyPair::generate()?;
        let cert = params.signed_by(&key, &self.issuer)?;
        Ok(Leaf {
            cert_pem: cert.pem(),
            key_pem: key.serialize_pem(),
            key_der: key.serialize_der(),
        })
    }
}
