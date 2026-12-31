# =============================================================================
# dscl_text.mojo -- the readers of what `dscl -read` writes: `dscl_value`, `is_hidden` and `group_members`.
# =============================================================================
#
# The port of `dscl_value`, `is_hidden` and `group_members` of crates/hostkeeper-daemon/src/login_account.rs (the three readers
# the Mac's update-account collector reads its user and group records with). `hostkeeper_daemon_ssh.login_account` holds the same
# three; that package is above this one, so they are written again here, and the one in `login_account` can import these.
#
# `dscl -read` writes `Key: value` on one line, or `Key:` and the value on the lines after it (each starting with white space);
# macOS 27 writes each key with its native prefix (`dsAttrTypeNative:IsHidden: 1`). The value is the rest of the key's line and the
# lines after it that start with white space, joined by a space; an absent key (`dscl` writes `No such key: Key`) has none.
#
# Deviations from the Rust: none; the lines are those of `hostkeeper_install._text.lines` and white space is `trim`'s (Unicode
# White_Space, as `str::trim`), the words of a group are `split_whitespace`'s.
#
# Not ported: nothing of the three readers.
# =============================================================================

from hostkeeper_install._text import ascii_lower, lines, trim

from hostkeeper_daemon_maintenance.texts import split_whitespace

comptime _NATIVE = "dsAttrTypeNative:"
"""What macOS 27 writes before each key of a record."""


def dscl_value(text: String, key: String) -> Optional[String]:
    """The value of `key` in what `dscl -read` wrote: the rest of its `Key:` line, or of its `dsAttrTypeNative:Key:` line, and the
    lines after it that start with white space, joined by a space; none when there is no such line."""
    var prefix = key + ":"
    var all = lines(text)
    var at = 0
    var value = String()
    var found = False
    while at < len(all):
        var line = all[at].copy()
        at += 1
        if line.startswith(_NATIVE):
            var cut_at = _NATIVE.byte_length()
            var rest = String(line[byte = cut_at :])
            line = rest^
        if line.startswith(prefix):
            value = trim(String(line[byte = prefix.byte_length() :]))
            found = True
            break
    if not found:
        return None
    while at < len(all):
        var line = all[at].copy()
        if not (line.startswith(" ") or line.startswith("\t")):
            break
        at += 1
        if value.byte_length() > 0:
            value += " "
        value += trim(line)
    return Optional[String](value^)


def is_hidden(record: String) -> Bool:
    """Whether the user record `dscl -read` wrote is hidden: its `IsHidden` (or `dsAttrTypeNative:IsHidden`) is `1`, `yes` or
    `true`, in any case."""
    var value = dscl_value(record, "IsHidden")
    if not value:
        return False
    var lower = ascii_lower(value.value())
    return lower == "1" or lower == "yes" or lower == "true"


def group_members(text: String) -> List[String]:
    """The members of a group record `dscl -read` wrote: the words of its `GroupMembership`."""
    var value = dscl_value(text, "GroupMembership")
    if not value:
        return List[String]()
    return split_whitespace(value.value())
