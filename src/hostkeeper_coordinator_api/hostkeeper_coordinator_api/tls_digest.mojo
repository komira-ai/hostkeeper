# =============================================================================
# tls_digest.mojo -- the digest a TLS source tells one look at its files from the last.
# =============================================================================
#
# The port of the `Seen` digest of crates/hostkeeper-tls/src/source.rs: the SHA-256 of the certificate, the key and the client CA, each as `[1]`, its length
# as eight big-endian bytes and its bytes, and a missing CA as `[0]` alone (so a missing CA is not an empty one, and a byte moved from one part to the next
# moves the digest). The SHA-256 is komira's; no primitive is written here.
# =============================================================================

from crypto import hex_lower, sha256


def _part(mut data: List[UInt8], bytes: Span[UInt8, _]):
    """Appends `[1]`, the length of `bytes` as eight big-endian bytes, and `bytes`."""
    data.append(1)
    var n = len(bytes)
    for shift in range(7, -1, -1):
        data.append(UInt8((n >> (8 * shift)) & 0xFF))
    for i in range(len(bytes)):
        data.append(bytes[i])


def pair_digest(cert: Span[UInt8, _], key: Span[UInt8, _], client_ca: Optional[List[UInt8]]) -> String:
    """The digest of a pair (and its client CA, when it has one) as 64 lower-case hexadecimal digits."""
    var data = List[UInt8]()
    _part(data, cert)
    _part(data, key)
    if client_ca:
        _part(data, Span(client_ca.value()))
    else:
        data.append(0)
    var digest = sha256(Span(data))
    return hex_lower(Span(digest))
