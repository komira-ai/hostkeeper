# hostkeeper_package

The pinned fetch of a package in Mojo: the port of the Rust crate `hostkeeper-package` (`crates/hostkeeper-package`), step H17 of
[the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this package is built and
tested beside it, and the switch is a later step. Every module is imported by its path
(`from hostkeeper_package.net import NetFetcher`).

The package fetches a package archive from the host's stores by its pin alone (size and SHA-256), into a staging file that is
removed on every path that does not hand it on, and checks offline that the archive is attested by the trusted signer of the
daemon's config.

## Modules

- `ports`: the two ports and the data that crosses them: `Fetcher` (one URL into a `Sink`, `get` and `get_request`), `Verifier`,
  `Url`, `Request`, `Limit`, `Got`, `NetError`, `Attest`, `Attested`, `VerifyError`, `CommitId`, `SourceRef`, and `url_origin`.
- `stores`: the host's `stores.toml` (`load`, `Stores`, `Store`): the stores a blob may be asked from, with their credentials and
  their rules.
- `stage`: the staging file (`create`, `TempFile`, `StagingFile`), the orphan sweep and the one download loop (`download`) that
  fills a file within its size cap and deadline.
- `entry`: `fetch_pinned`, step 1 of the fetch of an order's entry (mirrors first, then the artifact's locations).
- `bundle`, `der`: the attestation bundle's reading (`read`, `Facts`) and the DER of the certificate it carries.
- `failure`: `PackageFailure`, the outcome, class and reason a refusal is reported as.
- `net`: `NetFetcher`, the real `Fetcher` over a `Transport`; `HttpsTransport`, the host's transport over komira's `http_client`,
  and `BufferedBody`, its body; the readers of a `WWW-Authenticate` challenge, of a `Location` and of a token.
- `gh`: `GhVerifier`, the real `Verifier` (`gh attestation verify`, offline); `SystemRunner`, the child it runs through komira's
  `supervisor`; `OwnedBy`, the trust check of `gh` and of the trusted root; and the signer pattern.
- `fakes`: what the tests stand on: the scripted fetcher, the DER writer, the bundle generator, the host of the fetch rows.
- `_sys`, `_text` (private): the file layer over komira's `libc`, the one owner of the package's external calls (`IoError` is
  the Rust `io::Error`), and what Rust's `str` has that Mojo's `String` has not.

Not ported: nothing of the crate. The macOS installer package (`macos_pkg`, `mac_verify`) is not part of this crate.

Where the port differs from the Rust, a module's header says so. The decisions that recur:

- A trait object is a type parameter (`NetFetcher[T, C]`, `GhVerifier[R, T]`, `SystemRunner[C]`), a closure is data or a trait,
  and a sink ends a transfer by raising `Stop`. An error enum is one struct with a `kind` whose `write_to` writes the Rust
  `Display`, word for word.
- The transport is komira's `http_client` over TLS (`ureq` and rustls in Rust). Its errors are the text of `HttpError[<KIND>]`,
  sorted by `call_error`. The body of a response is streamed (`BufferedBody.read()`), so a package of any size reaches the staging
  file without being held in memory, within the byte limit of the sink.
- Redirects are followed by hand in `NetFetcher.get_request`, so that a store's credential is dropped at the first other origin;
  the transport itself follows none (`open_with`) or, made with `following_redirects`, a bounded number of `https://` ones.
- `gh` runs through komira's `supervisor` with its output on pipes (Rust keeps it in staging files): the child leads its own
  process group, which is killed whole at the deadline.
- A regular expression is never compiled: the signer pattern is built and handed to `gh`, and the tests read it with a matcher
  of their own.

## Examples

A `Bearer` challenge is read, and the token URL is the realm with `service` and `scope` percent-encoded; a `Location` is
resolved against the URL it came from and is taken only when it is `https://`:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from hostkeeper_package.net import resolve, token_request

var asked = token_request('Bearer realm="https://registry.example/token",service="registry",scope="repository:app:pull"')
assert_equal(asked.value().url(), "https://registry.example/token?service=registry&scope=repository%3Aapp%3Apull")
assert_equal(resolve("https://registry.example/v2/app/blobs/x", "/v2/other").value(), "https://registry.example/v2/other")
assert_false(Bool(resolve("https://registry.example/x", "http://registry.example/y")))
```

The pattern `gh` is given for the signing workflow names the configured workflow in any repository of the organisation, with
both config values escaped, and the first line of `gh`'s complaint is cut to printable ASCII for the log:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_package.fakes import signers
from hostkeeper_package.gh import complaint, signer_identity

var refs = List[String]()
refs.append("refs/heads/main")
assert_equal(
    signer_identity(signers("example-org", "release.yml", refs)),
    "^https://github\\.com/example-org/[^/]+/release\\.yml@refs/[^@]+$",
)
var said = List[UInt8]()
for b in String("gh: no attestation\nsecond line").as_bytes():
    said.append(b)
assert_equal(complaint(said), "gh: no attestation")
```

A file is trusted only when its owner is the wanted one and neither its group nor others can write it, and the refusal says
which:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_package.gh import judge

var refused = String()
try:
    judge(5, 0o644, 1000, List[UInt32]())
except e:
    refused = String(e)
assert_equal(refused, "owned by uid 5, not the trusted uid 1000")
try:
    judge(1000, 0o664, 1000, List[UInt32]())
except e:
    refused = String(e)
assert_equal(refused, "mode 664 lets the group or others write it")
```
