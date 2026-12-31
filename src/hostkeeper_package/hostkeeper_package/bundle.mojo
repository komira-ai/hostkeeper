# =============================================================================
# bundle.mojo -- the attestation bundle (a Sigstore bundle in JSON), read for what the verifier is asked to confirm, before
# anything has verified it:
#
#   * the commit: the one `gitCommit` among the `resolvedDependencies` of the provenance in the DSSE payload (the package's
#     own commit, as the attestation records it);
#   * the ref: the source repository ref (`1.3.6.1.4.1.57264.1.14`) of the signing certificate;
#   * the SHA-256 digests of the statement's subjects.
#
# None of these is believed: the verifier is asked to confirm the commit and the ref against the signed certificate, and the
# digest against the archive, so a bundle that lies about any of them fails verification. The bundle is at most
# `MAX_BUNDLE_BYTES` and is parsed only with komira `json` and the DER reader of `der`.
#
# The port of crates/hostkeeper-package/src/bundle.rs. `pxe update-hook prepare` reads the bundles of `netboot.json` and of
# the hostkeeper deb with it before it asks the same `ports.Verifier`.
#
# Deviations from the Rust: a JSON pointer is a list of steps (`_at`); komira `json` answers the first of two members of one
# name where serde_json answers the last.
# =============================================================================

from encoding import base64_decode
from json import JsonValue, parse_json_bytes

from hostkeeper_package.der import SOURCE_REPOSITORY_REF, fulcio, utf8_extension
from hostkeeper_package.ports import CommitId, SourceRef

comptime MAX_BUNDLE_BYTES: UInt64 = 1 << 20
"""The most bytes of a bundle."""
comptime BUNDLE_SUFFIX = ".sigstore.json"
"""Where a package's bundle is: the archive's URL with this appended. One constant, so another place is one change."""

comptime _NO_PAYLOAD = "the bundle has no DSSE payload"
comptime _BAD_PAYLOAD = "the DSSE payload is not a JSON statement in base64"
comptime _BAD_COMMIT = "the provenance does not name exactly one commit of 40 or 64 hex digits"
comptime _NO_CERTIFICATE = "the bundle has no certificate in base64"
comptime _NO_REF = "the certificate names no source ref"


struct Facts(Copyable, Movable):
    """What a bundle says about itself."""

    var commit: CommitId
    """The commit of the provenance."""
    var source_ref: SourceRef
    """The ref of the certificate."""
    var subjects: List[String]
    """The SHA-256 of each subject, lower-case."""

    def __init__(out self, var commit: CommitId, var source_ref: SourceRef, var subjects: List[String]):
        self.commit = commit^
        self.source_ref = source_ref^
        self.subjects = subjects^

    def lists(self, sha256: String) -> Bool:
        """Whether the statement lists `sha256` as a subject's digest."""
        for i in range(len(self.subjects)):
            if self.subjects[i] == sha256:
                return True
        return False


struct BundleInvalid(Copyable, Equatable, Movable, Writable):
    """What a bundle lacks, for the log: the text names the part."""

    var text: String
    """The part the bundle lacks."""

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _step(value: JsonValue, step: String) -> Optional[JsonValue]:
    """The member `step` of an object, or the element `step` of an array, as a JSON pointer's token."""
    if value.is_object():
        if not value.has(step):
            return None
        try:
            return Optional[JsonValue](value.get(step))
        except:
            return None
    if value.is_array():
        var bytes = step.as_bytes()
        if len(bytes) == 0 or len(bytes) > 9:
            return None
        if len(bytes) > 1 and bytes[0] == UInt8(ord("0")):
            return None
        var index = 0
        for b in bytes:
            if b < UInt8(ord("0")) or b > UInt8(ord("9")):
                return None
            index = index * 10 + (Int(b) - ord("0"))
        if index >= value.array_len():
            return None
        try:
            return Optional[JsonValue](value.element_at(index))
        except:
            return None
    return None


def _at(root: JsonValue, steps: List[String]) -> Optional[JsonValue]:
    """The value at the JSON pointer made of `steps`, if there is one."""
    var found = root.copy()
    for i in range(len(steps)):
        var next = _step(found, steps[i])
        if not next:
            return None
        found = next.take()
    return Optional[JsonValue](found^)


def _path(*steps: String) -> List[String]:
    var out = List[String]()
    for i in range(len(steps)):
        out.append(steps[i].copy())
    return out^


def _text_at(root: JsonValue, steps: List[String]) -> Optional[String]:
    """The text at the JSON pointer made of `steps`, if there is a string there."""
    var found = _at(root, steps)
    if not found or not found.value().is_string():
        return None
    try:
        return Optional[String](found.value().as_string())
    except:
        return None


def _statement_of(payload: String) -> Optional[JsonValue]:
    """The JSON statement the base64 `payload` holds."""
    try:
        var json = base64_decode(payload)
        return Optional[JsonValue](parse_json_bytes(json))
    except:
        return None


def _facts(bytes: List[UInt8]) raises BundleInvalid -> Facts:
    var bundle: JsonValue
    try:
        bundle = parse_json_bytes(bytes)
    except:
        raise BundleInvalid("the bundle is not JSON")
    var payload = _text_at(bundle, _path("dsseEnvelope", "payload"))
    if not payload:
        raise BundleInvalid(_NO_PAYLOAD)
    var parsed = _statement_of(payload.value())
    if not parsed:
        raise BundleInvalid(_BAD_PAYLOAD)
    var statement = parsed.take()
    var subjects = List[String]()
    var listed = _at(statement, _path("subject"))
    if listed and listed.value().is_array():
        for i in range(listed.value().array_len()):
            try:
                var subject = listed.value().element_at(i)
                var digest = _text_at(subject, _path("digest", "sha256"))
                if digest:
                    subjects.append(digest.value().lower())
            except:
                pass
    var commits = List[String]()
    var dependencies = _at(statement, _path("predicate", "buildDefinition", "resolvedDependencies"))
    if dependencies and dependencies.value().is_array():
        for i in range(dependencies.value().array_len()):
            try:
                var dependency = dependencies.value().element_at(i)
                var commit = _text_at(dependency, _path("digest", "gitCommit"))
                if commit:
                    var seen = False
                    for j in range(len(commits)):
                        if commits[j] == commit.value():
                            seen = True
                    if not seen:
                        commits.append(commit.value())
            except:
                pass
    var commit_id: Optional[CommitId] = None
    if len(commits) == 1:
        commit_id = CommitId.new(commits[0])
    if not commit_id:
        raise BundleInvalid(_BAD_COMMIT)
    var certificate: Optional[List[UInt8]] = None
    var places = List[List[String]]()
    places.append(_path("verificationMaterial", "certificate", "rawBytes"))
    places.append(_path("verificationMaterial", "x509CertificateChain", "certificates", "0", "rawBytes"))
    for i in range(len(places)):
        var text = _text_at(bundle, places[i])
        if text:
            try:
                certificate = Optional[List[UInt8]](base64_decode(text.value()))
            except:
                pass
            break
    if not certificate:
        raise BundleInvalid(_NO_CERTIFICATE)
    var found = utf8_extension(certificate.value(), fulcio(SOURCE_REPOSITORY_REF))
    var source_ref: Optional[SourceRef] = None
    if found:
        source_ref = SourceRef.new(found.value())
    if not source_ref:
        raise BundleInvalid(_NO_REF)
    return Facts(commit_id.take(), source_ref.take(), subjects^)


def read(bytes: List[UInt8]) raises BundleInvalid -> Facts:
    """Reads `bytes` as a bundle, or says what it lacks."""
    return _facts(bytes)
