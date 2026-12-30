# =============================================================================
# ssh_files.mojo -- the files of the sshd setup and the record they are made from.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ssh_files.rs (docs/design/ssh-through-coordinator.md section 3): the drop-in, the CA
# keys, the principals file of the login user and the revoked serials, and the record's checks before any of them is written.
#
# The record is checked first, because what it says goes into files sshd reads as root: the login user and the principal are
# words of a short alphabet, the CA keys are `type base64` pairs with the comment dropped, so a record cannot carry a second line
# or an option into a file. Writing goes through `file_replace.replace` (a temporary file beside the target, renamed over it,
# written only when the bytes differ), and `Snapshot` keeps what was there so a failed step puts it back.
#
# Deviations from the Rust:
#   * `SshState` is a struct over an integer with `comptime` constants, as the other enums are; `Refused.detail` is an owned
#     `String` where the Rust holds a `&'static str`.
#   * Paths are `String`s (`SshPaths` and `WantedFile` hold them), joined with `hostkeeper_steps._sys.join`; the files of a
#     directory are listed with `list_names`, which is sorted by byte order as the Rust sorts the paths it found.
#   * `plan`, `write`, `install`, `uninstall` and `Snapshot.restore` raise `Refused` or a `String` where the Rust returns a
#     `Result`; `wanted` takes the revoked list as an `Optional[List[UInt8]]`; the Rust tuples `(path, bytes)` are `WantedFile`.
#   * A word is split at ASCII white space (`ssh_effective.split_whitespace`) where Rust splits at Unicode white space; the
#     serials are sorted by insertion sort (no standard sort is used).
#   * The empty directory `own_dir` is removed with `unlinkat` (the `AT_REMOVEDIR` form of komira's libc), a failure of which is
#     ignored as in the Rust (`let _ = fs::remove_dir`).
# =============================================================================

from libc.at_calls import at_cwd, unlinkat
from libc.path_calls import FileKind

from hostkeeper_daemon.file_replace import Rendered, Replace, replace
from hostkeeper_daemon._sys import stat_follow
from hostkeeper_steps._sys import join, list_names, read_file, unlink_if_there

from hostkeeper_daemon_ssh.link_seam import PASSWORD_OFF, PushedSsh
from hostkeeper_daemon_ssh.ssh_effective import split_whitespace


@fieldwise_init
struct SshState(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The state a setup ends in: the closed set of the design's section 9 (`SshReport.state`)."""

    var value: Int

    comptime APPLIED = SshState(0)
    """The setup is in place."""
    comptime DISABLED = SshState(1)
    """The setup is off and its files are gone."""
    comptime BLOCKED_BY_ALLOW_LIST = SshState(2)
    """An allow or deny list keeps the login user out."""
    comptime SSHD_MISSING = SshState(3)
    """There is no sshd to set up."""
    comptime CONFIG_INVALID = SshState(4)
    """The record or the resulting configuration is not valid."""
    comptime RELOAD_FAILED = SshState(5)
    """sshd could not be started, reloaded or reached."""
    comptime WOULD_LOCK_OUT = SshState(6)
    """The change would stop an account from logging in."""
    comptime NO_LOGIN_USER = SshState(7)
    """The record names no login user."""
    comptime NO_INCLUDE = SshState(8)
    """The stock configuration does not include the drop-in directory."""
    comptime BLOCKED_BY_ACCESS_GROUP = SshState(9)
    """The Mac's ssh access group keeps the login user out."""
    comptime CERT_LOGIN_NOT_POSSIBLE = SshState(10)
    """A certificate alone cannot log the login user in."""
    comptime SHADOWED_BY_STOCK = SshState(11)
    """The stock configuration wins over the drop-in."""
    comptime UNSUPPORTED = SshState(12)
    """The host cannot take the setup."""

    def as_str(self) -> String:
        """Its wire name."""
        if self == Self.APPLIED:
            return "applied"
        if self == Self.DISABLED:
            return "disabled"
        if self == Self.BLOCKED_BY_ALLOW_LIST:
            return "blocked_by_allow_list"
        if self == Self.SSHD_MISSING:
            return "sshd_missing"
        if self == Self.CONFIG_INVALID:
            return "config_invalid"
        if self == Self.RELOAD_FAILED:
            return "reload_failed"
        if self == Self.WOULD_LOCK_OUT:
            return "would_lock_out"
        if self == Self.NO_LOGIN_USER:
            return "no_login_user"
        if self == Self.NO_INCLUDE:
            return "no_include"
        if self == Self.BLOCKED_BY_ACCESS_GROUP:
            return "blocked_by_access_group"
        if self == Self.CERT_LOGIN_NOT_POSSIBLE:
            return "cert_login_not_possible"
        if self == Self.SHADOWED_BY_STOCK:
            return "shadowed_by_stock"
        return "unsupported"

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.as_str())


struct Refused(Copyable, Equatable, Movable, Writable):
    """A setup that stopped, with the state it ends in and the keyword or class that says why: never an account name or a secret."""

    var state: SshState
    """The state the setup ends in."""
    var detail: String
    """The keyword or class that says why."""

    def __init__(out self, state: SshState, detail: String):
        self.state = state
        self.detail = detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.state == other.state and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.state, " (", self.detail, ")")


comptime DROP_IN = "10-hostkeeper.conf"
"""The name of the drop-in; `10-` so that it is read early where the directory is included early."""
comptime PRINCIPALS_PREFIX = "principals."
"""What the name of a principals file starts with."""
comptime REPLACE_TEMPORARY = "hostkeeper-ssh"
"""The name the temporary file of a write is made after."""


struct SshPaths(Copyable, Movable):
    """Where the files go."""

    var config_dir: String
    """The directory sshd's stock configuration includes: `/etc/ssh/sshd_config.d`."""
    var own_dir: String
    """The directory of the files the drop-in names: `/etc/ssh/hostkeeper`."""

    def __init__(out self, config_dir: String, own_dir: String):
        self.config_dir = config_dir.copy()
        self.own_dir = own_dir.copy()

    @staticmethod
    def linux() -> Self:
        """The places of a Linux host."""
        return Self("/etc/ssh/sshd_config.d", "/etc/ssh/hostkeeper")

    def drop_in(self) -> String:
        """The drop-in."""
        return join(self.config_dir, DROP_IN)

    def ca_keys(self) -> String:
        """The CA keys file."""
        return join(self.own_dir, "user_ca.pub")

    def revoked(self) -> String:
        """The revoked serials file."""
        return join(self.own_dir, "revoked")

    def principals(self, user: String) -> String:
        """The principals file of `user`."""
        return join(self.own_dir, "principals." + user)

    def candidate(self) -> String:
        """Where the drop-in is written to be checked, in a place no configuration includes."""
        return join(self.own_dir, "candidate.conf")

    def principals_template(self) -> String:
        """The principals file name with `%u`, as the drop-in writes it."""
        return self.own_dir + "/principals.%u"


struct Plan(Copyable, Equatable, Movable):
    """What a record asks for, once checked."""

    var ca_keys: List[String]
    """`type base64` lines."""
    var login_user: String
    """The account that logs in."""
    var principal: String
    """The principal its certificates carry."""
    var passwords_off: Bool
    """Whether password logins are turned off."""
    var serials: List[UInt64]
    """The revoked serials, sorted and without duplicates."""

    def __init__(
        out self,
        var ca_keys: List[String],
        login_user: String,
        principal: String,
        passwords_off: Bool,
        var serials: List[UInt64],
    ):
        self.ca_keys = ca_keys^
        self.login_user = login_user.copy()
        self.principal = principal.copy()
        self.passwords_off = passwords_off
        self.serials = serials^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.ca_keys == other.ca_keys
            and self.login_user == other.login_user
            and self.principal == other.principal
            and self.passwords_off == other.passwords_off
            and self.serials == other.serials
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def KEY_TYPES() -> List[String]:
    """The key types a CA public key may have."""
    return ["ssh-ed25519", "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521", "ssh-rsa"]


comptime MAX_CA_KEYS: Int = 2
"""The most CA keys a record carries: the one in use and the next, during a rotation."""


def _is_alphanumeric(b: UInt8) -> Bool:
    """Whether `b` is an ASCII letter or digit."""
    return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)


def plain(word: String, longest: Int) -> Bool:
    """Whether `word` is made of the characters of an account name or a principal."""
    var bytes = word.as_bytes()
    if len(bytes) == 0 or len(bytes) > longest or bytes[0] == UInt8(ord("-")):
        return False
    for b in bytes:
        if not (_is_alphanumeric(b) or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("-"))):
            return False
    return True


def ca_key(line: String) -> Optional[String]:
    """The `type base64` pair of an `authorized_keys` line, with the comment dropped; none when the line is anything else (an
    option, a second line, a key of another kind)."""
    var words = split_whitespace(line)
    if len(words) < 2:
        return Optional[String]()
    var kind = words[0].copy()
    var body = words[1].copy()
    var known = False
    for candidate in KEY_TYPES():
        if candidate == kind:
            known = True
    if not known:
        return Optional[String]()
    for b in body.as_bytes():
        if not (_is_alphanumeric(b) or b == UInt8(ord("+")) or b == UInt8(ord("/")) or b == UInt8(ord("="))):
            return Optional[String]()
    return Optional[String](kind + " " + body)


def _sorted_unique(serials: List[UInt64]) -> List[UInt64]:
    """`serials` in increasing order, each once."""
    var out = List[UInt64]()
    for serial in serials:
        var at = 0
        while at < len(out) and out[at] < serial:
            at += 1
        if at < len(out) and out[at] == serial:
            continue
        out.insert(at, serial)
    return out^


def plan(access: PushedSsh) raises Refused -> Plan:
    """The plan of an enabled `access`, or what is wrong with it.

    Raises:
        `no_login_user` for an empty login user; `config_invalid` with the field for any other record that cannot be written
        safely.
    """
    if len(access.login_user.as_bytes()) == 0:
        raise Refused(SshState.NO_LOGIN_USER, "login_user")
    if not plain(access.login_user, 32):
        raise Refused(SshState.CONFIG_INVALID, "login_user")
    var prefix = String("hk-host-")
    var principal_ok = access.principal.startswith(prefix) and plain(
        String(access.principal[byte = len(prefix.as_bytes()) :]), 120
    )
    if not principal_ok:
        raise Refused(SshState.CONFIG_INVALID, "principal")
    var keys = List[String]()
    for line in access.ca_public_keys:
        var key = ca_key(line)
        if not key:
            raise Refused(SshState.CONFIG_INVALID, "ca_public_keys")
        keys.append(key.value().copy())
    if len(keys) < 1 or len(keys) > MAX_CA_KEYS:
        raise Refused(SshState.CONFIG_INVALID, "ca_public_keys")
    return Plan(
        keys^,
        access.login_user,
        access.principal,
        access.password_auth == PASSWORD_OFF,
        _sorted_unique(access.revoked_serials),
    )


def render_drop_in(paths: SshPaths, passwords_off: Bool) -> List[UInt8]:
    """The bytes of the drop-in."""
    var text = (
        String("# Written by hostkeeper (ssh-v1); the coordinator's record replaces it. Do not edit.\n")
        + "TrustedUserCAKeys "
        + paths.ca_keys()
        + "\nAuthorizedPrincipalsFile "
        + paths.principals_template()
        + "\nRevokedKeys "
        + paths.revoked()
        + "\n"
    )
    if passwords_off:
        text += "PasswordAuthentication no\nKbdInteractiveAuthentication no\n"
    return List[UInt8](text.as_bytes())


def render_ca_keys(keys: List[String]) -> List[UInt8]:
    """The bytes of the CA keys file."""
    var text = String()
    for key in keys:
        text += key + "\n"
    return List[UInt8](text.as_bytes())


struct WantedFile(Copyable, Movable):
    """A file a plan wants: where it goes and what it holds."""

    var path: String
    var bytes: List[UInt8]

    def __init__(out self, path: String, var bytes: List[UInt8]):
        self.path = path.copy()
        self.bytes = bytes^


struct Wanted(Copyable, Movable):
    """The files a plan wants, by path."""

    var files: List[WantedFile]

    def __init__(out self, var files: List[WantedFile]):
        self.files = files^


def wanted(paths: SshPaths, plan: Plan, var revoked: Optional[List[UInt8]]) -> Wanted:
    """What `paths` and `plan` want written, the list of revoked serials as `revoked` when it is to be written (none: the file is
    left as it is)."""
    var files = List[WantedFile]()
    files.append(WantedFile(paths.drop_in(), render_drop_in(paths, plan.passwords_off)))
    files.append(WantedFile(paths.ca_keys(), render_ca_keys(plan.ca_keys)))
    files.append(WantedFile(paths.principals(plan.login_user), List[UInt8]((plan.principal + "\n").as_bytes())))
    if revoked:
        files.append(WantedFile(paths.revoked(), revoked.take()))
    return Wanted(files^)


def _is_principals(name: String) -> Bool:
    """Whether `name`, a file name, is that of a principals file."""
    return name.startswith(PRINCIPALS_PREFIX)


def _file_name(path: String) -> String:
    """The last part of `path`."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 1 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    var at = end
    while at > 0 and bytes[at - 1] != UInt8(ord("/")):
        at -= 1
    return String(path[byte=at:end])


def _other_principals(paths: SshPaths, keep: Optional[String]) -> List[String]:
    """Every `principals.*` file in the directory of the setup's own files, but `keep`."""
    var found = List[String]()
    var names: List[String]
    try:
        names = list_names(paths.own_dir)
    except:
        return found^
    for name in names:
        if not _is_principals(name):
            continue
        var path = join(paths.own_dir, name)
        if keep and keep.value() == path:
            continue
        found.append(path^)
    return found^


def _held(path: String) -> Optional[List[UInt8]]:
    """What the file `path` holds; none when it cannot be read."""
    try:
        return Optional[List[UInt8]](read_file(path))
    except:
        return Optional[List[UInt8]]()


struct _Held(Copyable, Movable):
    """A path and what it held: none when nothing could be read."""

    var path: String
    var bytes: Optional[List[UInt8]]

    def __init__(out self, path: String, var bytes: Optional[List[UInt8]]):
        self.path = path.copy()
        self.bytes = bytes^


struct Snapshot(Copyable, Movable):
    """What a set of paths held, to put back."""

    var held: List[_Held]

    def __init__(out self, var held: List[_Held]):
        self.held = held^

    @staticmethod
    def of(paths: SshPaths) -> Self:
        """What every file of the setup holds now: the drop-in, the CA keys, the revoked list and each principals file."""
        var every = List[String]()
        every.append(paths.drop_in())
        every.append(paths.ca_keys())
        every.append(paths.revoked())
        every.extend(_other_principals(paths, Optional[String]()))
        var held = List[_Held]()
        for path in every:
            held.append(_Held(path, _held(path)))
        return Self(held^)

    def restore(self, owner: UInt32, paths: SshPaths) raises String:
        """Puts every file back as it was: written where it held bytes, removed where it held none. A file that cannot be put
        back is named in the error.

        Raises:
            The paths that could not be restored.
        """
        var failed = List[String]()
        for entry in self.held:
            var failed_now = False
            if entry.bytes:
                try:
                    _ = write(entry.path, entry.bytes.value(), owner)
                except:
                    failed_now = True
            else:
                try:
                    _remove(entry.path)
                except:
                    failed_now = True
            if failed_now:
                failed.append(entry.path.copy())
        # A principals file the failed run made, which the snapshot does not list.
        for path in _other_principals(paths, Optional[String]()):
            var listed = False
            for entry in self.held:
                if entry.path == path:
                    listed = True
            if not listed:
                try:
                    _remove(path)
                except:
                    failed.append(path.copy())
        if len(failed) == 0:
            return
        var text = String("not restored: ")
        for i in range(len(failed)):
            if i > 0:
                text += ", "
            text += failed[i]
        raise text


def write(path: String, bytes: Span[UInt8, _], owner: UInt32) raises String -> Rendered:
    """Makes `path` hold `bytes`.

    Raises:
        What the write says, with the path.
    """
    try:
        return replace(path, bytes, owner, REPLACE_TEMPORARY)
    except e:
        if e.kind == Replace.NOT_A_FILE:
            raise path + ": not a file"
        raise path + ": " + String(e.error)


def _remove(path: String) raises String:
    """Removes `path`; nothing there is removed already."""
    try:
        _ = unlink_if_there(path)
    except e:
        raise String(e)


def install(paths: SshPaths, wanted: Wanted, owner: UInt32) raises String -> Bool:
    """Writes every file of `wanted` and removes the principals files of any other account; true when anything changed.

    Raises:
        The first path that could not be written or removed.
    """
    var changed = False
    var keep = Optional[String]()
    for file in wanted.files:
        var rendered = write(file.path, file.bytes, owner)
        if rendered.kind == Rendered.WRITTEN:
            changed = True
        if _is_principals(_file_name(file.path)):
            keep = Optional[String](file.path.copy())
    for stale in _other_principals(paths, keep):
        try:
            _remove(stale)
        except e:
            raise stale + ": " + e
        changed = True
    return changed


def _exists(path: String) -> Bool:
    """Whether anything is at `path`, a link followed; a path that cannot be looked at is read as nothing."""
    try:
        return Bool(stat_follow(path))
    except:
        return False


def uninstall(paths: SshPaths) raises String -> Bool:
    """Removes every file of the setup and its directories when they are empty; true when anything was there.

    Raises:
        The first path that could not be removed.
    """
    var every = List[String]()
    every.append(paths.drop_in())
    every.append(paths.ca_keys())
    every.append(paths.revoked())
    every.append(paths.candidate())
    every.extend(_other_principals(paths, Optional[String]()))
    var changed = False
    for path in every:
        if _exists(path):
            try:
                _remove(path)
            except e:
                raise path + ": " + e
            changed = True
    # Left in place when anything else is in it.
    try:
        unlinkat(at_cwd(), paths.own_dir, True)
    except:
        pass
    return changed


def _is_file(path: String) -> Bool:
    """Whether a regular file is at `path`, a link followed."""
    try:
        var found = stat_follow(path)
        return Bool(found) and found.value().kind == FileKind.REGULAR
    except:
        return False


def current(paths: SshPaths, wanted: Wanted) -> Bool:
    """Whether every file of `wanted` holds its bytes now, and the revoked list is there."""
    for file in wanted.files:
        var held = _held(file.path)
        if not held or held.value() != file.bytes:
            return False
    return _is_file(paths.revoked())
