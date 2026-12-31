# =============================================================================
# github.mojo -- what GitHub's JSON says of releases and attestations, and the
# arguments of `gh attestation verify`.
# =============================================================================
#
# The port of the parts of crates/xtask/src/release/github.rs that the
# coordinator updater uses: `Reader`, `parse_release`, `parse_asset`,
# `parse_attestation`, `verify_args`, `releases_of` and `attestations_of`.
# Every parse names the request or the command in each error
# (`<label> is missing or not <wanted>`). A field that is missing is read as
# JSON null, as Rust's `value["name"]` does, so `_field` never raises.
# =============================================================================

from json import JsonValue

from hostkeeper_config import debug_str

from hostkeeper_coordinator_update.contract import Commit, Signer
from hostkeeper_coordinator_update.ports import Attestation, PortError, Release, StoredAsset

comptime SIGNER_URI_START = "https://github.com/"
"""The start of the URI a signing certificate names the workflow by."""


def _field(value: JsonValue, key: String) -> JsonValue:
    """`value[key]`: the member, or null when `value` is not an object or has
    no such member."""
    if value.has(key):
        try:
            return value.get(key)
        except:
            return JsonValue.null()
    return JsonValue.null()


struct _Reader(Copyable, Movable):
    """Reads fields out of the JSON a command printed, and names the command
    in each error."""

    var what: String
    """The request or command line, the `what` of every error."""

    def __init__(out self, what: String):
        self.what = what.copy()

    def fail(self, label: String, wanted: String) -> PortError:
        return PortError(self.what, label + " is missing or not " + wanted)

    def string(self, value: JsonValue, label: String) raises PortError -> String:
        if value.is_string():
            try:
                return value.as_string()
            except:
                pass
        raise self.fail(label, "a string")

    def flag(self, value: JsonValue, label: String) raises PortError -> Bool:
        if value.is_bool():
            try:
                return value.as_bool()
            except:
                pass
        raise self.fail(label, "true or false")

    def list(self, value: JsonValue, label: String) raises PortError -> List[JsonValue]:
        if value.is_array():
            var out = List[JsonValue]()
            try:
                for i in range(value.array_len()):
                    out.append(value.element_at(i))
                return out^
            except:
                pass
        raise self.fail(label, "a list")


def _parse_asset(r: _Reader, asset: JsonValue) raises PortError -> StoredAsset:
    """One asset of a release; its digest is read from `sha256:<hex>`, none
    for any other text."""
    var name = r.string(_field(asset, "name"), "name")
    var sha256 = Optional[String]()
    var digest = _field(asset, "digest")
    if digest.is_string():
        try:
            var text = digest.as_string()
            if text.startswith("sha256:"):
                sha256 = Optional[String](String(text[byte=7:]))
        except:
            pass
    return StoredAsset(name^, sha256^)


def _parse_release(r: _Reader, release: JsonValue) raises PortError -> Release:
    """One entry of the releases list."""
    var tag = r.string(_field(release, "tag_name"), "tag_name")
    var commit = r.string(_field(release, "target_commitish"), "target_commitish")
    var draft = r.flag(_field(release, "draft"), "draft")
    var assets = List[StoredAsset]()
    var items = r.list(_field(release, "assets"), "assets")
    for i in range(len(items)):
        assets.append(_parse_asset(r, items[i]))
    return Release(tag^, commit^, draft, assets^)


def _parse_attestation(r: _Reader, element: JsonValue) raises PortError -> Attestation:
    """One element of the array `gh attestation verify --format json`
    prints."""
    var result = _field(element, "verificationResult")
    var certificate = _field(_field(result, "signature"), "certificate")
    var uri = r.string(_field(certificate, "buildSignerURI"), "buildSignerURI")
    var signer_workflow = String()
    var well_formed = False
    if uri.startswith(SIGNER_URI_START):
        var rest = String(uri[byte = String(SIGNER_URI_START).byte_length() :])
        var at = rest.find("@").or_else(-1)
        if at >= 0:
            signer_workflow = String(rest[byte=:at])
            well_formed = True
    if not well_formed:
        raise PortError(
            r.what,
            "buildSignerURI " + debug_str(uri) + " is not " + SIGNER_URI_START + "<workflow>@<ref>",
        )
    var source_ref = r.string(_field(certificate, "sourceRepositoryRef"), "sourceRepositoryRef")
    var source_commit = r.string(_field(certificate, "sourceRepositoryDigest"), "sourceRepositoryDigest")
    var subjects = List[String]()
    var items = r.list(_field(_field(result, "statement"), "subject"), "subject")
    for i in range(len(items)):
        subjects.append(r.string(_field(_field(items[i], "digest"), "sha256"), "subject sha256"))
    return Attestation(signer_workflow^, source_ref^, source_commit^, subjects^)


def verify_args(
    signer: Signer,
    file: String,
    bundle: Optional[String],
    extra: List[String],
    commit: Commit,
) -> List[String]:
    """The arguments of `gh attestation verify` for `file` by `signer` at
    `commit`: `--bundle` when one is given, then `extra` (the updater's
    `--custom-trusted-root <file>` and the issuer and predicate its offline
    check names), then the signer, ref, commit and runner flags and
    `--format json`. (Rust's refusal of a path that is not UTF-8 does not
    apply: a Mojo `String` is always text.)"""
    var args = List[String]()
    args.append("attestation")
    args.append("verify")
    args.append(file.copy())
    if bundle:
        args.append("--bundle")
        args.append(bundle.value().copy())
    for i in range(len(extra)):
        args.append(extra[i].copy())
    args.append("--repo")
    args.append(signer.repo.copy())
    args.append("--signer-workflow")
    args.append(signer.workflow.copy())
    var source_ref = signer.exact_ref()
    if source_ref:
        args.append("--source-ref")
        args.append(source_ref.value().copy())
    args.append("--source-digest")
    args.append(commit.as_str())
    if signer.signers.hosted_runner:
        args.append("--deny-self-hosted-runners")
    args.append("--format")
    args.append("json")
    return args^


def attestations_of(value: JsonValue, what: String) raises PortError -> List[Attestation]:
    """The attestations in what `gh attestation verify --format json`
    printed; `what` names the command in each error."""
    var r = _Reader(what)
    var out = List[Attestation]()
    var items = r.list(value, "the reply")
    for i in range(len(items)):
        out.append(_parse_attestation(r, items[i]))
    return out^


def releases_of(value: JsonValue, what: String) raises PortError -> List[Release]:
    """The releases in the JSON of GitHub's `GET /repos/<repo>/releases`;
    `what` names the request in each error."""
    var r = _Reader(what)
    var out = List[Release]()
    var items = r.list(value, "the reply")
    for i in range(len(items)):
        out.append(_parse_release(r, items[i]))
    return out^
