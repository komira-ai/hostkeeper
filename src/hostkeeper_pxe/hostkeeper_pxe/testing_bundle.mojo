# =============================================================================
# testing_bundle.mojo -- synthetic attestation bundles, as `hostkeeper_package`'s tests make them, and a fake `gh`. The port of
# crates/hostkeeper-pxe/src/testing/bundle.rs.
#
# A bundle is unsigned: a certificate that holds only the Fulcio extensions the bundle reader and the fake `gh` read (the build
# signer URI, the runner, the commit, the ref and the owner URI), and an in-toto statement naming one subject and one commit.
# The fake `gh` (`FakeGh`) is the attestation port of the daemon's real verifier, `GhVerifier`: it applies the flags
# `GhVerifier` passes to the bundle's certificate, as `gh attestation verify` would.
#
# Deviations from the Rust: the bundle is made with `hostkeeper_package.fakes`' (`bundle_json`), whose certificate and statement
# are the same bytes; `--cert-identity-regex` is matched by a matcher of the exact shape `signer_identity` writes (komira has no
# regular-expression library; `_compile` raises on any other construct, as test_gh_verify.mojo's does); the fake's counter and
# clock are shared handles.
# =============================================================================

from encoding import base64_decode
from json import JsonValue, parse_json_bytes
from std.memory import ArcPointer

from hostkeeper_config.daemon import TrustedSigners
from hostkeeper_package._sys import IoError
from hostkeeper_package.fakes import BundleSpec, bundle_json, bytes_of, sha256_hex
from hostkeeper_package.gh import FileTrust, GhVerifier, Ran, Runner, Spawn, TrustError
from hostkeeper_steps._sys import read_file
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_pxe._json_edit import member

comptime ORGANISATION = "example-org"
"""The organisation the tests trust."""
comptime WORKFLOW = ".github/workflows/artifacts.yml"
comptime MAIN = "refs/heads/main"
comptime COMMIT = "0123456789abcdef0123456789abcdef01234567"


def signers() -> TrustedSigners:
    """The trusted signer of the tests."""
    var refs = List[String]()
    refs.append(MAIN)
    return TrustedSigners(String(ORGANISATION), String(WORKFLOW), refs^, True)


struct Signer(Copyable, Movable):
    """Who made a bundle, and what it attests."""

    var organisation: String
    var workflow: String
    var source_ref: String

    def __init__(out self, organisation: String, workflow: String, source_ref: String):
        self.organisation = organisation.copy()
        self.workflow = workflow.copy()
        self.source_ref = source_ref.copy()

    @staticmethod
    def trusted() -> Self:
        """The trusted signer."""
        return Self(String(ORGANISATION), String(WORKFLOW), String(MAIN))


def bundle(signer: Signer, subject: String) -> List[UInt8]:
    """The bundle of `signer` attesting the bytes whose SHA-256 is `subject`."""
    return bytes_of(
        bundle_json(
            BundleSpec(
                signer.organisation,
                "tool",
                signer.workflow,
                signer.source_ref,
                String(COMMIT),
                String(COMMIT),
                "github-hosted",
                "asset",
                subject,
            )
        )
    )


def uris(der: List[UInt8]) -> List[String]:
    """The UTF8String values of a DER certificate that are URIs of github.com."""
    var found = List[String]()
    var prefix = String("https://github.com/")
    var n = len(der)
    if n < 2:
        return found^
    for at in range(n - 2):
        var length = Int(der[at + 1])
        if at + 2 + length > n:
            continue
        if der[at] != 0x0C:
            continue
        var text = String(unsafe_from_utf8=Span(der)[at + 2 : at + 2 + length])
        if text.startswith(prefix):
            found.append(text^)
    return found^


struct GhMode(Copyable, Equatable, Movable):
    """How the fake `gh` behaves."""

    comptime CHECKS: Int = 0
    """Applies its flags to the bundle, as `gh` does."""
    comptime MISSING: Int = 1
    """Cannot be started."""
    comptime SLOW: Int = 2
    """Answers yes, after moving the clock past every deadline."""
    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct _Runs(Movable):
    var count: Int

    def __init__(out self):
        self.count = 0


struct FakeGh(Runner, Copyable, Movable):
    """The fake `gh`: checks `--owner` against the certificate's owner URI, `--cert-identity-regex` against its build signer URI,
    and that the statement lists the archive's SHA-256. Each check that fails ends it with status 1 and a line naming the flag.
    It counts its runs."""

    var mode: GhMode
    var runs: ArcPointer[_Runs]
    var clock: FakeClock

    def __init__(out self, mode: GhMode, clock: FakeClock):
        self.mode = mode.copy()
        self.runs = ArcPointer[_Runs](_Runs())
        self.clock = clock.copy()

    def count(self) -> Int:
        """The times it ran."""
        return self.runs[].count

    def run(self, spawn: Spawn) raises IoError -> Ran:
        self.runs[].count += 1
        if self.mode.kind == GhMode.MISSING:
            raise IoError.own(IoError.NOT_FOUND, "entity not found")
        if self.mode.kind == GhMode.SLOW:
            self.clock.sleep_secs(1_000_000)
            return Ran(Optional[Int](0), False, List[UInt8](), List[UInt8]())
        var args = spawn.args.copy()
        var bundle_path = self._value(args, "--bundle")
        var owner = self._value(args, "--owner")
        var regex = self._value(args, "--cert-identity-regex")
        var read: List[UInt8]
        var archive: List[UInt8]
        try:
            read = read_file(bundle_path)
            archive = read_file(args[2])
        except e:
            raise IoError.own(IoError.NOT_FOUND, String(e))
        var parsed: JsonValue
        var der: List[UInt8]
        var statement: String
        try:
            parsed = parse_json_bytes(read)
            der = base64_decode(self._text(parsed, "verificationMaterial", "certificate", "rawBytes"))
            statement = String(
                unsafe_from_utf8=Span(base64_decode(self._text(parsed, "dsseEnvelope", "payload", "")))
            )
        except e:
            raise IoError.own(IoError.INVALID_DATA, String(e))
        var found = uris(der)
        var signer_uri = String()
        var owner_uri = String()
        var seen_signer = False
        var seen_owner = False
        for uri in found:
            if "@" in uri:
                if not seen_signer:
                    signer_uri = uri.copy()
                    seen_signer = True
            elif not seen_owner:
                owner_uri = uri.copy()
                seen_owner = True
        var names = List[String]()
        var oks = List[Bool]()
        names.append("--owner")
        oks.append(owner_uri == "https://github.com/" + owner)
        names.append("--cert-identity-regex")
        var matched = False
        try:
            matched = _matches(regex, signer_uri)
        except e:
            raise IoError.own(IoError.INVALID_INPUT, String(e))
        oks.append(matched)
        names.append("the subject digest")
        oks.append(sha256_hex(archive) in statement)
        for i in range(len(names)):
            if not oks[i]:
                return Ran(
                    Optional[Int](1), False, bytes_of("gh: verification failed: " + names[i] + "\n"), List[UInt8]()
                )
        return Ran(Optional[Int](0), False, List[UInt8](), List[UInt8]())

    def _value(self, args: List[String], flag: String) -> String:
        for at in range(len(args) - 1):
            if args[at] == flag:
                return args[at + 1].copy()
        return String()

    def _text(self, root: JsonValue, a: String, b: String, c: String) raises -> String:
        var first = member(root, a)
        if not first:
            return String()
        var second = member(first.value(), b)
        if not second:
            return String()
        if c.byte_length() == 0:
            return second.value().text.copy()
        var third = member(second.value(), c)
        if not third:
            return String()
        return third.value().text.copy()


struct TrustAll(FileTrust, Copyable, Movable):
    """A `FileTrust` that trusts every file: the tests' `gh` and trusted root are not files."""

    def __init__(out self):
        pass

    def check(self, path: String) raises TrustError:
        pass


comptime Verifier = GhVerifier[FakeGh, TrustAll]
"""The daemon's verifier over the fake `gh`."""


def verifier(var gh: FakeGh, home: String) -> Verifier:
    """The daemon's verifier over the fake `gh`, running in `home`."""
    return Verifier("/the-tests/gh", "/the-tests/trusted_root.json", home, gh^, TrustAll())


struct _Piece(Copyable, Movable):
    """One piece of the signer pattern: a byte that must be there, or one or more bytes that are not `byte`."""

    var literal: Bool
    var byte: UInt8

    def __init__(out self, literal: Bool, byte: UInt8):
        self.literal = literal
        self.byte = byte


def _compile(pattern: String) raises -> List[_Piece]:
    """The pieces of an anchored pattern of the shape `signer_identity` writes: `^`, bytes (a metacharacter escaped by a
    backslash), classes `[^x]+`, and `$`. Raises on any other construct."""
    var bytes = pattern.as_bytes()
    var n = len(bytes)
    if n < 2 or bytes[0] != UInt8(ord("^")) or bytes[n - 1] != UInt8(ord("$")):
        raise Error("not anchored: " + pattern)
    var out = List[_Piece]()
    var i = 1
    while i < n - 1:
        var c = bytes[i]
        if c == UInt8(ord("\\")):
            if i + 1 >= n - 1:
                raise Error("dangling escape: " + pattern)
            out.append(_Piece(True, bytes[i + 1]))
            i += 2
        elif c == UInt8(ord("[")):
            if (
                i + 4 >= n - 1
                or bytes[i + 1] != UInt8(ord("^"))
                or bytes[i + 3] != UInt8(ord("]"))
                or bytes[i + 4] != UInt8(ord("+"))
            ):
                raise Error("not a class of the shape [^x]+: " + pattern)
            out.append(_Piece(False, bytes[i + 2]))
            i += 5
        elif (
            c == UInt8(ord("+"))
            or c == UInt8(ord("*"))
            or c == UInt8(ord("?"))
            or c == UInt8(ord("("))
            or c == UInt8(ord("|"))
        ):
            raise Error("a construct the matcher does not read: " + pattern)
        else:
            out.append(_Piece(True, c))
            i += 1
    return out^


def _match_from(pieces: List[_Piece], piece: Int, text: Span[UInt8, _], at: Int) -> Bool:
    """Whether `pieces[piece:]` match all of `text[at:]`."""
    if piece == len(pieces):
        return at == len(text)
    if pieces[piece].literal:
        return at < len(text) and text[at] == pieces[piece].byte and _match_from(pieces, piece + 1, text, at + 1)
    var length = 0
    while at + length < len(text) and text[at + length] != pieces[piece].byte:
        length += 1
        if _match_from(pieces, piece + 1, text, at + length):
            return True
    return False


def _matches(pattern: String, text: String) raises -> Bool:
    """Whether the anchored pattern `pattern` matches all of `text`."""
    return _match_from(_compile(pattern), 0, text.as_bytes(), 0)
