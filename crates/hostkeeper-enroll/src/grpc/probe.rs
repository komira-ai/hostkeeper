//! The probe: the CA a coordinator's chain ends in, read before anything is sent.
//!
//! Its TLS configuration has one verifier, [`Pinned`], which takes a chain only when the last
//! certificate of it (the CA it ends in) has the pinned `ca_sha256` and the coordinator's own
//! certificate chains to that CA alone for the coordinator's name, as a server's; any other chain
//! is refused, so the dial goes on to the coordinator's next address. The verifier keeps the CA of
//! the first chain it took, and of the first chain it refused for its CA, for
//! [`super::GrpcEnroll::presented_ca_der`]. No application data is sent on the connection: the
//! dial hands it back once the handshake completed, and it is dropped. Every call after it
//! verifies the coordinator's certificate against that CA alone (`grpc.rs`).

use std::sync::{Arc, Mutex, PoisonError};

use hostkeeper_config::daemon::Sha256Hex;
use rustls::client::WebPkiServerVerifier;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::crypto::{CryptoProvider, verify_tls12_signature, verify_tls13_signature};
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{
    CertificateError, ClientConfig, ConfigBuilder, DigitallySignedStruct, RootCertStore,
    SignatureScheme, WantsVerifier,
};

use crate::verify::sha256_hex;

/// The CAs the verifier saw, by the DER of each.
#[derive(Debug, Default)]
pub(super) struct Seen {
    /// The CA of the first chain taken: the pinned one.
    pub pinned: Option<Vec<u8>>,
    /// The CA of the first chain refused because its CA is not the pinned one.
    pub other: Option<Vec<u8>>,
}

/// Where the verifier keeps what it saw. Clones share it.
#[derive(Clone, Debug, Default)]
pub(super) struct Sight(Arc<Mutex<Seen>>);

impl Sight {
    /// What the verifier saw, leaving nothing.
    pub fn take(&self) -> Seen {
        std::mem::take(&mut *self.0.lock().unwrap_or_else(PoisonError::into_inner))
    }

    /// Keeps `ca` as the pinned CA, or as another, when none was kept there yet.
    fn keep(&self, ca: &[u8], pinned: bool) {
        let mut seen = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let slot = match pinned {
            true => &mut seen.pinned,
            false => &mut seen.other,
        };
        slot.get_or_insert_with(|| ca.to_vec());
    }
}

/// The probe's verifier; see the module documentation.
#[derive(Debug)]
struct Pinned {
    pin: Sha256Hex,
    provider: Arc<CryptoProvider>,
    sight: Sight,
}

impl ServerCertVerifier for Pinned {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp_response: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let ca = intermediates.last().unwrap_or(end_entity);
        if sha256_hex(ca) != self.pin.as_str() {
            self.sight.keep(ca, false);
            return Err(rustls::Error::InvalidCertificate(
                CertificateError::UnknownIssuer,
            ));
        }
        let mut roots = RootCertStore::empty();
        roots.add_parsable_certificates([ca.clone().into_owned()]);
        WebPkiServerVerifier::builder_with_provider(Arc::new(roots), Arc::clone(&self.provider))
            .build()
            .map_err(|_| rustls::Error::InvalidCertificate(CertificateError::BadEncoding))?
            .verify_server_cert(end_entity, intermediates, server_name, ocsp_response, now)?;
        self.sight.keep(ca, true);
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls12_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        verify_tls13_signature(
            message,
            cert,
            dss,
            &self.provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// The TLS configuration of the probe, from `builder` over `provider`: it takes the chain of the
/// CA whose SHA-256 is `pin` ([`Pinned`]) and presents no client certificate. Also where its
/// verifier keeps what it saw.
pub(super) fn config(
    pin: &Sha256Hex,
    provider: Arc<CryptoProvider>,
    builder: ConfigBuilder<ClientConfig, WantsVerifier>,
) -> (ClientConfig, Sight) {
    let sight = Sight::default();
    let verifier = Pinned {
        pin: pin.clone(),
        provider,
        sight: sight.clone(),
    };
    let config = builder
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(verifier))
        .with_no_client_auth();
    (config, sight)
}
