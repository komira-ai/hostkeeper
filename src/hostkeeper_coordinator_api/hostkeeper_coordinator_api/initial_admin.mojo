# =============================================================================
# initial_admin.mojo -- the initial-admin file: the first owner a coordinator adopts from a file the operator wrote.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/initial_admin.rs. The deploy step writes a file, `--initial-admin-file`, TOML with four keys:
# an `id` (random, one for each file), the `user`, a `password` in plain text, and `valid_until` in Unix seconds. The file is read under the rule of
# a secret file (a regular file owned by the coordinator's user, mode 0600 or 0400); each look (`adopt_initial_admin`) is:
#
# - no file: nothing (`ABSENT`);
# - `valid_until` is not in the future: the user's initial credential is voided when this file's `id` is the one the record adopted and the password
#   was not yet changed, `initial_password_expired` is audited (unless the password was changed already), and the file is deleted (`EXPIRED`);
# - the record already holds this `id`: nothing, so a restart never resets a password twice (`ALREADY_ADOPTED`);
# - otherwise the password is hashed with Argon2id and the user is made, or, for a user that exists, given the new hash, enabled, and made to change it;
#   `user_bootstrap` is audited first (`ADOPTED`). A file that asks for more than `max_secs` past the clock is refused.
#
# The clock is the wall clock of the `Api` (`unix_now`); no error and no log line holds the password or its hash. `delete_if_adopted` is what the
# password change and the reset of a password call: the file is deleted once its user has chosen a password.
#
# Differences from the Rust: the settings and the clock are the `Api`'s (its `passwords` and `unix_now`), so `InitialAdmin` holds the path and the
# limit only; the Postgres rows (`PgAdmin`) and the `Panicked` outcome of a look that was cancelled are not ported (no rows adapter in this step, and a
# look here is a call). The file is deleted with `unlinkat`; a file already gone counts as deleted.
# =============================================================================

from libc.at_calls import at_cwd, unlinkat
from libc.sys_error import Errno
from toml import TomlKind, parse_toml

from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.audit_actions import INITIAL_PASSWORD_EXPIRED, USER_BOOTSTRAP
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.errors_accounts import AccountsError, TokenNameError
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from hostkeeper_wire.secret import SecretError, SecretErrorKind, error_kind_text, read_secret

from hostkeeper_coordinator_fleet.caller import TokenName
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_groups.text_bytes import is_utf8, text_of

from hostkeeper_coordinator_api.account_builders import UserEdit, with_user, with_user_edited
from hostkeeper_coordinator_api.account_store import AccountsEdit
from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.passwords import PasswordError, PolicyError

comptime FLAG: StaticString = "--initial-admin-file"
"""The flag that names the file, which the texts of its errors name instead of its path."""

comptime MAX_VALID_SECS: UInt64 = 3600
"""The longest an initial password may be valid for, whatever `--initial-password-secs` says."""

comptime MAX_FILE_BYTES: Int = 4096
"""The most bytes of the file."""

comptime MAX_ID_BYTES: Int = 128
"""The most bytes of an `id`."""


struct InitialAdmin(Copyable, Movable, Writable):
    """The file an initial admin is read from, and how long its password may be valid."""

    var path: String
    """`--initial-admin-file`."""
    var max_secs: UInt64
    """`--initial-password-secs`, at most `MAX_VALID_SECS`."""

    def __init__(out self, path: String, max_secs: UInt64 = MAX_VALID_SECS):
        self.path = path.copy()
        self.max_secs = max_secs if max_secs < MAX_VALID_SECS else MAX_VALID_SECS

    def write_to(self, mut writer: Some[Writer]):
        writer.write("InitialAdmin { max_secs: ", self.max_secs, ", .. }")


struct Outcome(Copyable, Equatable, Movable):
    """What one look did."""

    comptime ABSENT: UInt8 = 0
    """There is no file."""
    comptime ADOPTED: UInt8 = 1
    """The file's user was made, or given the file's password."""
    comptime ALREADY_ADOPTED: UInt8 = 2
    """The record already holds this file's `id`: nothing was done."""
    comptime EXPIRED: UInt8 = 3
    """The file had expired: it was deleted."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct InitialAdminError(Copyable, Movable, Writable):
    """Why a look did not finish. The text names the flag, never the path or the password."""

    comptime READ: UInt8 = 0
    """The file could not be read, or breaks the rule of a secret file: `secret`."""
    comptime TOO_LONG: UInt8 = 1
    comptime NOT_TEXT: UInt8 = 2
    comptime SHAPE: UInt8 = 3
    comptime ID: UInt8 = 4
    comptime USER: UInt8 = 5
    """The user is no name: `user`."""
    comptime POLICY: UInt8 = 6
    """The password breaks the policy: `policy`."""
    comptime TOO_FAR: UInt8 = 7
    """`valid_until` is more than `secs` past the clock."""
    comptime HASH: UInt8 = 8
    """The password could not be hashed: `hash`."""
    comptime STORE: UInt8 = 9
    """The user could not be stored: `store`."""
    comptime DELETE: UInt8 = 10
    """The expired file could not be deleted: `errno`."""
    comptime AUDIT: UInt8 = 11
    """The audit entry could not be written: `audit`."""

    var kind: UInt8
    var secret: SecretError
    var user: TokenNameError
    var policy: PolicyError
    var secs: UInt64
    var hash: PasswordError
    var store: AccountsError
    var errno: Int
    var audit: OpsError

    def __init__(out self, kind: UInt8):
        self.kind = kind
        self.secret = SecretError.io(String(), String())
        self.user = TokenNameError.grammar()
        self.policy = PolicyError(PolicyError.TOO_SHORT)
        self.secs = 0
        self.hash = PasswordError(PasswordError.HASH, String())
        self.store = AccountsError(AccountsError.IO)
        self.errno = 0
        self.audit = OpsError(OpsError.IO)

    def write_to(self, mut writer: Some[Writer]):
        var k = self.kind
        if k == Self.READ:
            writer.write(self.secret)
            return
        writer.write(FLAG, ": ")
        if k == Self.TOO_LONG:
            writer.write("it is over ", MAX_FILE_BYTES, " bytes")
        elif k == Self.NOT_TEXT:
            writer.write("it is not UTF-8")
        elif k == Self.SHAPE:
            writer.write("it is not TOML holding id, user, password and valid_until")
        elif k == Self.ID:
            writer.write("id is 1 to ", MAX_ID_BYTES, " bytes of visible ASCII")
        elif k == Self.USER:
            writer.write("user: ", self.user)
        elif k == Self.POLICY:
            writer.write("password: ", self.policy)
        elif k == Self.TOO_FAR:
            writer.write("valid_until is more than --initial-password-secs (", self.secs, ") from now")
        elif k == Self.HASH:
            writer.write(self.hash)
        elif k == Self.STORE:
            writer.write("the user was not stored: ", self.store)
        elif k == Self.DELETE:
            writer.write("the expired file was not deleted: ", error_kind_text(self.errno))
        else:
            writer.write("the audit entry was not written: ", self.audit)


struct RawFile(Copyable, Movable):
    """The file as written. Not `Writable`: it holds the password."""

    var id: String
    var user: String
    var password: String
    var valid_until: UInt64

    def __init__(out self, var id: String, var user: String, var password: String, valid_until: UInt64):
        self.id = id^
        self.user = user^
        self.password = password^
        self.valid_until = valid_until


def _failure(kind: UInt8) -> InitialAdminError:
    return InitialAdminError(kind)


def _parsed(bytes: List[UInt8]) -> Optional[RawFile]:
    """The four keys of the file: `id`, `user`, `password` (texts) and `valid_until` (a whole number, not negative), and no other; none for any
    other document."""
    try:
        var doc = parse_toml(Span(bytes))
        if len(doc.keys()) != 4:
            return Optional[RawFile]()
        if not (doc.has("id") and doc.has("user") and doc.has("password") and doc.has("valid_until")):
            return Optional[RawFile]()
        var until = doc.get("valid_until").as_int()
        if until < 0:
            return Optional[RawFile]()
        return Optional[RawFile](
            RawFile(
                doc.get("id").as_string(), doc.get("user").as_string(), doc.get("password").as_string(), UInt64(until)
            )
        )
    except:
        return Optional[RawFile]()


def _shape(bytes: List[UInt8]) raises InitialAdminError -> RawFile:
    """The file's four keys; raises `SHAPE` for any other document."""
    var parsed = _parsed(bytes)
    if not parsed:
        raise _failure(InitialAdminError.SHAPE)
    return parsed.take()


def read_file(path: String) raises InitialAdminError -> Optional[RawFile]:
    """The file's content, read and checked as far as it can be without the accounts; none when there is no file. Raises `READ`, `TOO_LONG`,
    `NOT_TEXT`, `SHAPE`, `ID` or `USER`."""
    var bytes: List[UInt8]
    try:
        bytes = read_secret(path, String(FLAG), UInt64(MAX_FILE_BYTES))
    except why:
        if why.kind == SecretErrorKind.IO and why.detail == error_kind_text(2):
            return Optional[RawFile]()
        var failed = _failure(InitialAdminError.READ)
        failed.secret = why^
        raise failed^
    if len(bytes) > MAX_FILE_BYTES:
        raise _failure(InitialAdminError.TOO_LONG)
    if not is_utf8(bytes):
        raise _failure(InitialAdminError.NOT_TEXT)
    var file = _shape(bytes)
    var id = file.id.as_bytes()
    if len(id) < 1 or len(id) > MAX_ID_BYTES:
        raise _failure(InitialAdminError.ID)
    for i in range(len(id)):
        if id[i] < 0x21 or id[i] > 0x7E:
            raise _failure(InitialAdminError.ID)
    try:
        _ = TokenName.parse(file.user)
    except why:
        var failed = _failure(InitialAdminError.USER)
        failed.user = why^
        raise failed^
    return Optional[RawFile](file^)


def _delete(path: String) raises InitialAdminError:
    """Deletes the file; one that is already gone (another look, or a password change, deleted it) is deleted."""
    try:
        unlinkat(at_cwd(), path, False)
    except why:
        if why.errno == Errno.ENOENT:
            return
        var failed = _failure(InitialAdminError.DELETE)
        failed.errno = Int(why.code)
        raise failed^


def _audit[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], action: String, user: String) raises InitialAdminError:
    """The entry of `action` by the coordinator about `user`, written before the change it is about."""
    var entry = AuditEntry.new(String(COORDINATOR), action)
    entry.subject = Optional[String](user.copy())
    try:
        var open = api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
        _ = api.coordinator.core.ops.land(open^, entry^)
    except why:
        var failed = _failure(InitialAdminError.AUDIT)
        failed.audit = why^
        raise failed^


struct _Void(UserEdit):
    """The edit that voids the initial credential."""

    def __init__(out self):
        pass

    def apply(mut self, mut user: User):
        user.initial_void = True


struct _VoidEdit(AccountsEdit):
    var user: String

    def __init__(out self, user: String):
        self.user = user.copy()

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user_edited(held, self.user, _Void())


struct _Granted(UserEdit):
    var wanted: User

    def __init__(out self, var wanted: User):
        self.wanted = wanted^

    def apply(mut self, mut user: User):
        user.hash = self.wanted.hash.copy()
        user.enabled = True
        user.must_change = True
        user.initial_expires_at = self.wanted.initial_expires_at
        user.initial_id = self.wanted.initial_id.copy()
        user.initial_void = False


struct _Adopt(AccountsEdit):
    """The accounts with the user of the file made, or, for one that exists, given `hash` as an initial password to change: enabled, `must_change`,
    good until `valid_until`, and recording the file's `id`."""

    var user: User

    def __init__(out self, var user: User):
        self.user = user^

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        if not held.user(self.user.name):
            return with_user(held, self.user.copy())
        return with_user_edited(held, self.user.name, _Granted(self.user.copy()))


def _change[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock, X: AccountsEdit
](mut api: Api[B, E, K, S, C], mut edit: X) raises InitialAdminError:
    try:
        api.accounts.change(edit)
    except why:
        var failed = _failure(InitialAdminError.STORE)
        failed.store = why^
        raise failed^


def expire_file[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], file: RawFile) raises InitialAdminError -> Outcome:
    """The file has expired: its user's initial credential is voided if this file's `id` made it and the password was not changed, the expiry is
    audited unless the password had been changed already, and then the file is deleted. In that order, so that a store or an audit that cannot write
    leaves the file, and the next look does it again."""
    var void = False
    var changed = False
    var held = api.accounts.user(file.user)
    if held:
        var user = held.value().copy()
        var mine = Bool(user.initial_id) and user.initial_id.value() == file.id
        void = mine and Bool(user.initial_expires_at) and not user.initial_void
        changed = mine and not user.initial_expires_at
    if void:
        var edit = _VoidEdit(file.user)
        _change(api, edit)
    if not changed:
        _audit(api, String(INITIAL_PASSWORD_EXPIRED), file.user)
    _delete(_path_of(api))
    return Outcome(Outcome.EXPIRED)


def _path_of[B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](api: Api[B, E, K, S, C]) -> String:
    """The path of the file; none is held when the `Api` has no initial admin."""
    if api.initial_admin:
        return api.initial_admin.value().path.copy()
    return String()


def adopt_initial_admin[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C]) raises InitialAdminError -> Outcome:
    """One look at the file, and what it asks for done to the accounts, audited in the operations state. Raises: the file is refused (nothing is
    changed), the user could not be stored, the expired file could not be deleted, or the entry could not be audited."""
    if not api.initial_admin:
        return Outcome(Outcome.ABSENT)
    var max_secs = api.initial_admin.value().max_secs
    var found = read_file(_path_of(api))
    if not found:
        return Outcome(Outcome.ABSENT)
    var file = found.take()
    var now = api.unix_now()
    if now >= file.valid_until:
        return expire_file(api, file)
    var held = api.accounts.user(file.user)
    if held and held.value().initial_id and held.value().initial_id.value() == file.id:
        return Outcome(Outcome.ALREADY_ADOPTED)
    if file.valid_until - now > max_secs:
        var failed = _failure(InitialAdminError.TOO_FAR)
        failed.secs = max_secs
        raise failed^
    try:
        api.passwords.check_policy(file.password, file.user, Optional[String]())
    except why:
        var failed = _failure(InitialAdminError.POLICY)
        failed.policy = why^
        raise failed^
    var hash: String
    try:
        hash = api.passwords.hash(file.password).as_str()
    except why:
        var failed = _failure(InitialAdminError.HASH)
        failed.hash = why^
        raise failed^
    # Audited first, as the expiry is: an audit that cannot be written leaves the user unmade and the next look does both again, where an audit after
    # the store would be lost for good (the next look finds the id adopted).
    _audit(api, String(USER_BOOTSTRAP), file.user)
    var user = User()
    user.name = file.user.copy()
    user.hash = hash^
    user.enabled = True
    user.must_change = True
    user.initial_expires_at = Optional[UInt64](file.valid_until)
    user.initial_id = Optional[String](file.id.copy())
    user.initial_void = False
    user.created_by = String(COORDINATOR)
    user.created_at = now
    var edit = _Adopt(user^)
    _change(api, edit)
    return Outcome(Outcome.ADOPTED)


def delete_if_adopted[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](api: Api[B, E, K, S, C], user: String, id: String) raises InitialAdminError:
    """Deletes the file if it is the one `id` names for `user`: the file a password the user has now changed came from. A file of another user or
    another `id` stays, and so does one that is not there; so does every file when the `Api` has no initial admin. Called after the change, which has
    already voided what the file would grant. Raises: the file cannot be read, or the file that is the user's cannot be deleted. The expiry of the
    file deletes it at the next look in either case."""
    if not api.initial_admin:
        return
    var path = api.initial_admin.value().path.copy()
    var found = read_file(path)
    if not found:
        return
    var file = found.take()
    if file.user != user or file.id != id:
        return
    _delete(path)
