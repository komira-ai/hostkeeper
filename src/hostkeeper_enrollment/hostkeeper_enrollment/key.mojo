# =============================================================================
# key.mojo -- the CA's two files, as far as this package names them: the paths
# and why the CA could not start.
# =============================================================================
#
# The port of the types of crates/hostkeeper-enrollment/src/ca/key.rs that need
# no file: `CaFiles` and `CaError`. This package reads and writes no file (the
# key file's owner and mode check needs komira's trusted open, step K57; the
# store's file port is not ported, Decision D5): `Ca.make` and `Ca.load` (issue.mojo) work on
# the bytes, and the paths only name a file in a refusal. The key is one PKCS#8
# DER file of an ECDSA P-256 key, mode 0600; the certificate is the self-signed
# CA certificate, DER, mode 0644. Its SHA-256 is what every daemon config pins,
# so it is made once and read back on every start.
#
# The Rust variants `Io`, `KeyNotPrivate`, `Missing`, `Exists` and `BadPath` are
# the file port's and come with it.
# =============================================================================


@fieldwise_init
struct CaFiles(Copyable, Movable):
    """The paths of the CA's files, which only the refusal texts name."""

    var key: String
    """The key, PKCS#8 DER, mode 0600."""
    var certificate: String
    """The CA certificate, DER, mode 0644."""


struct CaError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why the CA could not start."""

    comptime BAD_KEY: Int = 0
    """The key file is not a PKCS#8 ECDSA P-256 key."""

    comptime BAD_CERTIFICATE: Int = 1
    """The certificate file is not a DER certificate."""

    comptime CERTIFICATE_NOT_OF_KEY: Int = 2
    """The certificate file is not the certificate of the key."""

    comptime CLOCK_OUT_OF_RANGE: Int = 3
    """The clock reads a time whose 20-year window a certificate cannot hold."""

    comptime SIGNING: Int = 4
    """The signing library failed."""

    var kind: Int
    """One of the constants."""
    var path: String
    """The path of the file at fault."""
    var reason: String
    """Why: komira's message for a key or certificate that is not DER, or the signing library's."""
    var now: UInt64
    """The time the clock read, for `CLOCK_OUT_OF_RANGE`."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.path = String()
        self.reason = String()
        self.now = 0

    @staticmethod
    def bad_key(path: String, reason: String) -> Self:
        """The key file `path` is not a PKCS#8 ECDSA P-256 key, for `reason`."""
        var e = Self(Self.BAD_KEY)
        e.path = path.copy()
        e.reason = reason.copy()
        return e^

    @staticmethod
    def bad_certificate(path: String, reason: String) -> Self:
        """The certificate file `path` is not a DER certificate, for `reason`."""
        var e = Self(Self.BAD_CERTIFICATE)
        e.path = path.copy()
        e.reason = reason.copy()
        return e^

    @staticmethod
    def certificate_not_of_key(path: String) -> Self:
        """The certificate `path` does not carry the CA key's public key."""
        var e = Self(Self.CERTIFICATE_NOT_OF_KEY)
        e.path = path.copy()
        return e^

    @staticmethod
    def clock_out_of_range(now: UInt64) -> Self:
        """The clock reads `now`, whose CA validity window does not fit a certificate."""
        var e = Self(Self.CLOCK_OUT_OF_RANGE)
        e.now = now
        return e^

    @staticmethod
    def signing(reason: String) -> Self:
        """The signing library failed, with `reason`."""
        var e = Self(Self.SIGNING)
        e.reason = reason.copy()
        return e^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.BAD_KEY:
            writer.write("the CA key file ", self.path, " is not a PKCS#8 ECDSA P-256 key: ", self.reason)
        elif self.kind == Self.BAD_CERTIFICATE:
            writer.write("the CA certificate file ", self.path, " is not a DER certificate: ", self.reason)
        elif self.kind == Self.CERTIFICATE_NOT_OF_KEY:
            writer.write("the CA certificate ", self.path, " does not carry the CA key's public key")
        elif self.kind == Self.CLOCK_OUT_OF_RANGE:
            writer.write("the clock reads ", self.now, ", whose CA validity window does not fit a certificate")
        else:
            writer.write("making the CA failed: ", self.reason)
