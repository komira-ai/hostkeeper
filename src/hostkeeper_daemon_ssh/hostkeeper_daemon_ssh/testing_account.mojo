# =============================================================================
# testing_account.mojo -- a scratch login account and the small helpers the tests of `authorized_keys` share.
# =============================================================================
#
# The port of the helpers at the top of crates/hostkeeper-daemon/src/authorized_keys_tests.rs (`scratch`, `me`, `my_group`,
# `account`, `ssh`, `file`, `mode`, `keys`, `block`, `merge`, `keys_of`, `names`): an account whose home is a new directory in a
# scratch directory, owned by the test's own user and group, never the real `~/.ssh` or `/root`. Nothing here asserts.
#
# Deviations from the Rust:
#   * The scratch directory is `name` below komira's `runtime_paths.test_tmpdir()` (`hostkeeper_steps.fakes.scratch`); what an
#     earlier run left under the name is removed first, so each test names its own directory.
#   * `merge` and `keys_of` raise the `BlockError` (the Rust returns it as a `Result`); `merge_refused`, `keys_refused` and
#     `put_refused` give the error of a call that must fail, and fail the test (they raise a plain error) when it did not.
#   * `keys` takes the fills as a list of `Int`, and `block` is the text of a file holding the block of a set.
#   * The helpers on bytes (`raw`, `bytes_of`, `cat`, `cat3`, `latin1`, `describe`, `write_bytes`) stand for the `Vec<u8>` and
#     `fs::write` calls of the Rust tests, since Mojo strings are UTF-8 and a hand line that is not UTF-8 is a list of bytes.
# =============================================================================

from libc.process_calls import getegid
from runtime_paths import test_tmpdir

from hostkeeper_steps._sys import geteuid, join, list_names, lstat, mkdir
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.fakes import scratch

from hostkeeper_daemon._sys import stat_follow, write_plain
from hostkeeper_daemon_ssh.authorized_keys import BEGIN, END, BlockError, KeysFileError, block_keys, merged, put
from hostkeeper_daemon_ssh.login_account import Account
from hostkeeper_daemon_ssh.testing_keys import key


def me() -> UInt32:
    """The effective user id of the test."""
    return geteuid()


def my_group() -> UInt32:
    """The effective group id of the test."""
    return getegid()


def scratch_root(name: String) raises -> String:
    """A new empty scratch directory `name` below the test's temporary directory; `name` is the test's own."""
    return scratch(test_tmpdir(), name)


def account_in(root: String) raises -> Account:
    """An account `ops` whose home is a new directory `home` in `root`, as the test's own user and group."""
    var home = join(root, "home")
    mkdir(home)
    return Account(String("ops"), me(), my_group(), home^)


def scratch_account(name: String) raises -> Account:
    """An account `ops` whose home is a new scratch directory owned by the test's own user and group; `name` is the test's own."""
    return account_in(scratch_root(name))


def ssh_dir(account: Account) -> String:
    """The `.ssh` of the account's home."""
    return join(account.home, ".ssh")


def keys_file(account: Account) -> String:
    """The `authorized_keys` of the account's `.ssh`."""
    return join(ssh_dir(account), "authorized_keys")


def mode_of(path: String) raises -> Int:
    """The permission bits of what `path` leads to (a link is followed)."""
    return stat_follow(path).value().mode & 0o7777


def inode_of(path: String) raises -> Int:
    """The inode of what `path` leads to (a link is followed): a new one after a file is replaced by a rename."""
    return stat_follow(path).value().inode


def exists(path: String) -> Bool:
    """Whether anything is at `path`, a link not followed (a dangling link is there)."""
    try:
        return Bool(lstat(path))
    except:
        return False


def names_of(dir: String) raises -> List[String]:
    """The names in the directory `dir`, in byte order."""
    return list_names(dir)


def keys(fills: List[Int]) -> List[String]:
    """The keys `testing_keys.key(fill, "ops laptop")` of the fills, in order."""
    var out = List[String]()
    for i in range(len(fills)):
        out.append(key(fills[i], "ops laptop"))
    return out^


def block(set: List[String]) -> String:
    """The text of a file holding the block of `set`: the begin line, a line for each key, the end line."""
    var text = String(BEGIN) + "\n"
    for i in range(len(set)):
        text += set[i] + "\n"
    text += String(END) + "\n"
    return text^


def raw(*bytes: Int) -> List[UInt8]:
    """The given bytes, each of 0 to 255, as a list: for a hand line that is not UTF-8."""
    var out = List[UInt8]()
    for i in range(len(bytes)):
        out.append(UInt8(bytes[i]))
    return out^


def bytes_of(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    var utf8 = text.as_bytes()
    for i in range(len(utf8)):
        out.append(utf8[i])
    return out^


def cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """The bytes of `a` and then `b`."""
    var out = List[UInt8]()
    for i in range(len(a)):
        out.append(a[i])
    for i in range(len(b)):
        out.append(b[i])
    return out^


def cat3(a: List[UInt8], b: List[UInt8], c: List[UInt8]) -> List[UInt8]:
    """The bytes of `a`, `b` and then `c`."""
    return cat(cat(a, b), c)


def latin1(prefix: String, byte: Int, suffix: String) -> List[UInt8]:
    """`prefix`, the one byte `byte` (which is not UTF-8 when it is above 127 and alone) and `suffix`, as bytes."""
    var out = bytes_of(prefix)
    out.append(UInt8(byte))
    var tail = suffix.as_bytes()
    for i in range(len(tail)):
        out.append(tail[i])
    return out^


def describe(bytes: Span[UInt8, _]) -> String:
    """The bytes as text for a failure message, each byte that is not UTF-8 shown as U+FFFD."""
    return utf8_lossy(bytes)


def write_bytes(path: String, bytes: List[UInt8]) raises:
    """Writes `bytes` to `path`, made (mode 0666 less the umask) or truncated with its mode kept: `fs::write`."""
    write_plain(path, Span(bytes))


def merge(current: String, set: List[String]) raises BlockError -> String:
    """`merged` over the text of a file of valid UTF-8, as text."""
    var bytes = merged(current.as_bytes(), set)
    return String(unsafe_from_utf8=Span(bytes))


def keys_of(current: String) raises BlockError -> List[String]:
    """`block_keys` over the text of a file of valid UTF-8."""
    return block_keys(current.as_bytes())


def merge_refused(current: String, set: List[String]) raises -> BlockError:
    """Why `merged` refuses `current`; raises a plain error when it does not."""
    try:
        _ = merged(current.as_bytes(), set)
    except e:
        return e.copy()
    raise Error("merged did not refuse: " + current)


def keys_refused(current: Span[UInt8, _]) raises -> BlockError:
    """Why `block_keys` refuses `current`; raises a plain error when it does not."""
    try:
        _ = block_keys(current)
    except e:
        return e.copy()
    raise Error("block_keys did not refuse: " + describe(current))


def put_refused(account: Account, set: List[String]) raises -> KeysFileError:
    """Why `put` writes nothing for `account`; raises a plain error when it does not refuse."""
    try:
        _ = put(account, set)
    except e:
        return e.copy()
    raise Error("put did not refuse")
