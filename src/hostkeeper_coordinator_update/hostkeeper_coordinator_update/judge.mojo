# =============================================================================
# judge.mojo -- what is wrong with the attestations a verifier answered for
# one file.
# =============================================================================
#
# The port of `judge` of crates/xtask/src/release/check.rs: the check that
# runs on what the verifier printed, after the verifier's own check. Every
# attestation must name the signer's workflow, a ref one of the signer's globs
# matches, the pinned source commit and the file's SHA-256; each way it does
# not is one line of `problems`, with the texts of the Rust.
# =============================================================================

from hostkeeper_coordinator_update.contract import Commit, Signer
from hostkeeper_coordinator_update.ports import Attestation, PortError


def judge(
    label: String,
    verified: List[Attestation],
    failure: Optional[PortError],
    digest: String,
    signer: Signer,
    commit: Commit,
    mut problems: List[String],
):
    """Appends to `problems`, one line each, what is wrong with the answer of
    the verifier for one form of one asset.

    `failure` is the verifier's error, when it failed (`verified` is then not
    looked at); an empty `verified` is `<label>: no attestation`. Else every
    attestation of `verified` must name `signer`'s workflow, a ref `signer`
    allows, the source commit `commit` and `digest` among its subjects.

    Args:
        label: What the lines start with (`<asset> (offline)`).
        verified: The attestations the verifier answered.
        failure: The verifier's error, none when it answered.
        digest: The SHA-256 of the file, 64 lowercase hex digits.
        signer: Who must have signed.
        commit: The commit the signing run must have built.
        problems: Where the lines go.
    """
    if failure:
        problems.append(label + ": " + String(failure.value()))
        return
    if len(verified) == 0:
        problems.append(label + ": no attestation")
        return
    for i in range(len(verified)):
        ref a = verified[i]
        if a.signer_workflow != signer.workflow:
            problems.append(label + ": signed by " + a.signer_workflow + ", not " + signer.workflow)
        if not signer.signers.allows_ref(a.source_ref):
            problems.append(label + ": attests the ref " + a.source_ref + ", not " + signer.refs_text())
        if a.source_commit != commit.as_str():
            problems.append(
                label + ": attests the commit " + a.source_commit + ", not the pin " + String(commit)
            )
        var named = False
        for j in range(len(a.subjects)):
            if a.subjects[j] == digest:
                named = True
        if not named:
            problems.append(label + ": does not name the file's SHA-256 " + digest)
