# =============================================================================
# test_dscl_text.mojo -- the readers of what `dscl -read` writes: `dscl_value`, `is_hidden` and `group_members`.
# =============================================================================
#
# The same readers as those of crates/hostkeeper-daemon/src/login_account.rs (`dscl_value`, `is_hidden`, `group_members`), which the
# Mac's update-account collector reads its user and group records with. The Mojo `hostkeeper_daemon_ssh.login_account` holds them
# too and cannot be imported from here (that package is above this one); its tests of them are in test_login_account_dscl.mojo.
#
# Tests:
#   test_a_value_is_the_rest_of_its_line_and_the_lines_that_continue_it  -- the rest of the key's line, the continuation lines
#       (white space first) joined by a space, a value on the line after the key, an absent key, an empty value. Catches a
#       continuation not joined, a value that runs on into the next key, an absent key read as an empty value.
#   test_a_key_written_with_the_native_prefix_is_read  -- `dsAttrTypeNative:IsHidden: 1` is `IsHidden`; another native key is not.
#       Catches macOS 27's prefix unread.
#   test_only_a_true_is_hidden_hides_the_record  -- `1`, `yes`, `true` in any case hide; `0`, no key and another word do not.
#       Catches a hidden account counted visible.
#   test_the_members_of_a_group_are_its_words  -- the words, on the key's line or the lines after it; none for no key. Catches a
#       member lost across a line.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.dscl_text import dscl_value, group_members, is_hidden


def _value_is(text: String, key: String, expected: String) raises:
    var value = dscl_value(text, key)
    assert_true(Bool(value))
    assert_equal(value.value(), expected)


# Proves a value is the rest of its key's line plus the lines after it that start with white space, joined by a space, whether the
# value follows the key or starts on the next line; an absent key has none and an empty value is empty. Catches a continuation line
# not joined, a value that runs on into the next key, and an absent key read as an empty value.
def test_a_value_is_the_rest_of_its_line_and_the_lines_that_continue_it() raises:
    _value_is("NFSHomeDirectory:\n /Volumes/homes/alice\nPrimaryGroupID: 20\n", "NFSHomeDirectory", "/Volumes/homes/alice")
    _value_is("Key: a\n\tb\nOther: c\n", "Key", "a b")
    _value_is("Key:\nOther: c\n", "Key", "")
    _value_is("Key:   padded   \n", "Key", "padded")
    assert_false(Bool(dscl_value("Other: c\n", "Key")))
    assert_false(Bool(dscl_value("No such key: Key\n", "Key")))


# Proves a key written with macOS 27's native prefix is read as the key, and the prefix on another key is not. Catches the prefix
# unread, so a hidden account counts as visible.
def test_a_key_written_with_the_native_prefix_is_read() raises:
    _value_is("dsAttrTypeNative:IsHidden:\n 1\nRecordName: bob\n", "IsHidden", "1")
    _value_is("dsAttrTypeNative:IsHidden: 1\n", "IsHidden", "1")
    assert_false(Bool(dscl_value("dsAttrTypeNative:Other: 1\n", "IsHidden")))


# Proves a record is hidden for `1`, `yes` and `true` in any case, with or without the native prefix, and for no other value or key.
# Catches a hidden account counted visible, or a word read as hidden.
def test_only_a_true_is_hidden_hides_the_record() raises:
    assert_true(is_hidden("IsHidden: 1\n"))
    assert_true(is_hidden("IsHidden: YES\n"))
    assert_true(is_hidden("IsHidden: True\n"))
    assert_true(is_hidden("dsAttrTypeNative:IsHidden: 1\nRecordName: bob\n"))
    assert_false(is_hidden("dsAttrTypeNative:IsHidden: 0\nRecordName: bob\n"))
    assert_false(is_hidden("IsHidden: maybe\n"))
    assert_false(is_hidden("RecordName: bob\n"))
    assert_false(is_hidden(""))


# Proves the members of a group are the words of its `GroupMembership`, wherever dscl wrote them, and a group with no such key has
# none. Catches a member lost across a line.
def test_the_members_of_a_group_are_its_words() raises:
    assert_equal(group_members("GroupMembership: root alice\n"), [String("root"), String("alice")])
    assert_equal(group_members("GroupMembership:\n root\n alice\nNext: x\n"), [String("root"), String("alice")])
    assert_equal(len(group_members("No such key: GroupMembership\n")), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
