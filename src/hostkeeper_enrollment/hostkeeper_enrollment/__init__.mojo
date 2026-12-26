"""`hostkeeper_enrollment`: the names enrollment deals in, certificate validity and the certificate authority, in Mojo
(docs/design/mojo-hostkeeper.md, step H7). The port of the `names`, `validity` and `ca` modules of the Rust crate
`hostkeeper-enrollment`, module by module:

- `names`: `HostId`, `Role`, `ServiceName`, `KeyHash`, `MacAddress` and `BadName`.
- `validity`: `UnixClock`, `SystemClock` and `Window`.
- `profile`: the profile a certificate request is held to: `check_request`, `P256Key`, `VerifiedRequest`, `ProfileError`.
- `issue`: the certificates the CA signs: `Ca`, `Certificate`, `SignError` and the constants of the profiles.
- `key`: the CA's key and certificate as bytes: `Ca.make`, `Ca.load`, `CaFiles` and `CaError`.
- `bundle`: the CA certificate with its SHA-256, and a host certificate read back: `CaBundle`, `HostCertificate`,
  `PollBundle`.

The package reads no file: the caller reads the CA's two files (the owner and mode check of the key file comes with
komira's trusted open, step K57) and writes what `Ca.make` returns. The enrollment store (`enroll`, `fs`) is step H10.
"""
