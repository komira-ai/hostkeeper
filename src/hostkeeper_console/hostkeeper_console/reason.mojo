# =============================================================================
# reason.mojo -- the reason of a console audit line (decision D4 of the console broker's design).
# =============================================================================
#
# The port of crates/hostkeeper-console/src/reason.rs: the operator's reason first, then the details of the session (its id,
# kind, the attaching peer, its duration and bytes), each as `key=value` after `; `, the whole cut at the audit's 256 bytes on
# a character boundary.
# =============================================================================

comptime MAX_REASON_BYTES = 256
"""The most bytes the audit keeps of a reason."""


def audit_reason(reason: String, details: List[Tuple[String, String]]) -> String:
    """The reason of a console audit line: `reason`, then each of `details` as `; key=value` (no `; ` before the first when the
    reason is empty), cut at `MAX_REASON_BYTES` on a character boundary."""
    var text = reason.copy()
    for i in range(len(details)):
        if len(text.as_bytes()) > 0:
            text += "; "
        text += details[i][0]
        text += "="
        text += details[i][1]
    var bytes = text.as_bytes()
    var end = min(len(bytes), MAX_REASON_BYTES)
    while end > 0 and end < len(bytes) and (bytes[end] & 0xC0) == 0x80:
        end -= 1
    return String(text[byte=0:end])
