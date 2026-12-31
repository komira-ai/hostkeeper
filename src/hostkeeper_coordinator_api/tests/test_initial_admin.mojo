# =============================================================================
# test_initial_admin.mojo -- the initial-admin file: what a look does to the users and the audit, which files it refuses and with what text.
# =============================================================================
#
# Owned by group G4 (accounts). Ports crates/hostkeeper-coordinator/src/initial_admin_tests.rs under its Rust names, driven through
# `adopt_initial_admin(api)` and `delete_if_adopted(api, user, id)`; the wall clock is the rig's (`rig.unix.set`), a number the test sets.
#
# Differences, each a test or a note:
# - `a_look_that_panicked_or_was_cancelled_is_a_refusal_that_says_so` is not ported: it is about a tokio join handle, and there is none.
# - `password_settings_the_algorithm_refuses_stop_the_set_up` is `Passwords.new` of test_passwords.mojo (the settings are the `Api`'s, and a coordinator
#   cannot be made with refused ones); here `an_initial_admin_holds_its_path_and_an_hour_at_most_and_prints_nothing_of_the_file` pins what `InitialAdmin` holds.
# - `a_coordinator_without_the_flag_looks_at_nothing_and_with_it_acts` is `a_coordinator_without_the_flag_looks_at_nothing_and_with_it_acts` over
#   `Api.initial_admin` (none: ABSENT).
# - `the_tick_applies_a_file_that_appears_and_refuses_one_that_is_bad_without_stopping` is the Rust tokio ticker of step H14; here it is the same
#   sequence of looks, one after another on the manual clock (a bad file raises and the next look goes on), which is what the ticker calls.
# - `an_expired_file_that_is_already_gone_when_deleted_is_deleted` needs the seam of the Rust `expire(&file, ...)`: `read_file` and `expire_file`.
# - The Postgres rows (`PgAdmin`, store/postgres/tests/admin_rows.rs) are not ported here: the contract of this step has no rows adapter.
# - The tests that need a directory a user may not write skip, with the reason printed, when the test runs as root.
# =============================================================================

from std.os import mkdir, remove, rmdir
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat
from runtime_paths import test_tmpdir

from hostkeeper_coordinator_groups.testing import UNIX
from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.fake import Fake, audit_failure, store_failure
from hostkeeper_wire.secret import SecretErrorKind, euid

from hostkeeper_coordinator_api.account_builders import UserEdit, with_enabled, with_user, with_user_edited
from hostkeeper_coordinator_api.account_store import AccountStore, AccountsEdit
from hostkeeper_coordinator_api.initial_admin import (
    FLAG,
    MAX_VALID_SECS,
    InitialAdmin,
    InitialAdminError,
    Outcome,
    adopt_initial_admin,
    delete_if_adopted,
    expire_file,
    read_file,
)
from hostkeeper_coordinator_api.passwords import PolicyError, StoredHash, Verdict
from hostkeeper_coordinator_api.testing import ApiRig

comptime PASSWORD: StaticString = "k7Pq9xWm3Rt5Vb2NcH8dZs4F"
comptime NOW: UInt64 = UNIX + 1000
comptime FILE: StaticString = "initial-admin.toml"


def _text(id: String, user: String, password: String, valid_until: UInt64) -> String:
    return String("id = \"", id, "\"\nuser = \"", user, "\"\npassword = \"", password, "\"\nvalid_until = ", valid_until, "\n")


struct _Look(Movable):
    """A look at a file in a scratch directory, by the rig's wall clock, over a fake store."""

    var rig: ApiRig
    var dir: String

    def __init__(out self, name: String, max_secs: UInt64 = 3600) raises:
        self.rig = ApiRig()
        self.dir = test_tmpdir() + "/" + name
        if exists(self.dir):
            fchmodat(at_cwd(), self.dir, 0o700)
            if exists(self.path()):
                remove(self.path())
        else:
            mkdir(self.dir)
        self.rig.api.initial_admin = Optional[InitialAdmin](InitialAdmin(self.path(), max_secs))

    def path(self) -> String:
        return self.dir + "/" + String(FILE)

    def put(self, text: String, mode: Int) raises:
        """A file of mode 0400 is not written over: it is replaced, as the deploy step does."""
        if exists(self.path()):
            remove(self.path())
        with open(self.path(), "w") as file:
            file.write(text)
        fchmodat(at_cwd(), self.path(), mode)

    def put_for(self, id: String, user: String, secs: UInt64) raises:
        """A good file for `user`, good for `secs` from NOW."""
        self.put(_text(id, user, String(PASSWORD), NOW + secs), 0o400)

    def put_bytes(self, bytes: List[UInt8]) raises:
        if exists(self.path()):
            remove(self.path())
        with open(self.path(), "w") as file:
            file.write_bytes(bytes)
        fchmodat(at_cwd(), self.path(), 0o400)

    def at(mut self, secs: UInt64):
        self.rig.unix.set(secs)

    def finish(self) raises:
        """Takes the scratch directory away."""
        fchmodat(at_cwd(), self.dir, 0o700)
        if exists(self.path()):
            remove(self.path())
        rmdir(self.dir)


struct _Result(Movable):
    """What a look did: its outcome, or the error it raised."""

    var outcome: Optional[Outcome]
    var error: Optional[InitialAdminError]

    def __init__(out self, var outcome: Optional[Outcome], var error: Optional[InitialAdminError]):
        self.outcome = outcome^
        self.error = error^

    def is_ok(self) -> Bool:
        return Bool(self.outcome)

    def kind(self) -> UInt8:
        return self.outcome.value().kind


def _look(mut look: _Look) -> _Result:
    try:
        return _Result(Optional[Outcome](adopt_initial_admin(look.rig.api)), None)
    except e:
        return _Result(None, Optional[InitialAdminError](e.copy()))


def _error_text(mut look: _Look) -> String:
    """The text of the error of a look; empty when it did not raise."""
    var result = _look(look)
    if result.error:
        return String(result.error.value())
    return String()


def _audit(look: _Look) raises -> List[String]:
    """The audit as `seq by action subject`, in order."""
    var out = List[String]()
    var entries = look.rig.api.coordinator.core.ops.audit_after(0)
    for i in range(len(entries)):
        out.append(String(entries[i].seq, " ", entries[i].by, " ", entries[i].action, " ", entries[i].subject.value()))
    return out^


def _entries(look: _Look, actions: List[String]) raises -> Bool:
    """Whether the audit is exactly `actions` (`action subject`), by `coordinator` and numbered from 1."""
    var got = _audit(look)
    if len(got) != len(actions):
        return False
    for i in range(len(actions)):
        if got[i] != String(i + 1, " coordinator ", actions[i]):
            return False
    return True


struct _Chosen(UserEdit):
    var hash: String

    def __init__(out self, hash: String):
        self.hash = hash.copy()

    def apply(mut self, mut user: User):
        user.hash = self.hash.copy()
        user.must_change = False
        user.initial_expires_at = None
        user.initial_void = True
        user.last_login_at = Optional[UInt64](NOW + 5)


struct _Chose(AccountsEdit):
    """Break-glass: the user chose a password, made another user, and was then disabled in error."""

    var hash: String

    def __init__(out self, hash: String):
        self.hash = hash.copy()

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        var edited = with_user_edited(held, "admin", _Chosen(self.hash))
        var bob = User()
        bob.name = "bob"
        bob.hash = self.hash.copy()
        bob.enabled = True
        bob.created_by = "admin"
        bob.created_at = NOW
        return with_enabled(with_user(edited, bob^), "admin", False)


struct _Changed(UserEdit):
    """The password was changed: no longer to be changed, no expiry."""

    def __init__(out self):
        pass

    def apply(mut self, mut user: User):
        user.must_change = False
        user.initial_expires_at = None


struct _ChangedEdit(AccountsEdit):
    def __init__(out self):
        pass

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        return with_user_edited(held, "admin", _Changed())


def _verifies(mut look: _Look, password: String, user: User) -> Bool:
    return look.rig.api.passwords.verify(password, StoredHash(user.hash)).kind == Verdict.RIGHT


def _skip_as_root() -> Bool:
    if euid() == 0:
        print("skipped: root writes into a directory whatever its mode")
        return True
    return False


# Proves: a fresh file makes the user who must change the password (enabled, not void, valid until the file's second, adopted from the file's id, made by
# `coordinator` now, never signed in), whose hash verifies the file's password, audits the bootstrap, and leaves the file.
# Catches: an initial admin whose password is not the file's, or whose adoption is not audited, or a file deleted before the password is changed.
def test_a_fresh_file_makes_the_user_who_must_change_the_password_and_audits_the_bootstrap() raises:
    var look = _Look("ia_fresh")
    look.put_for("id-1", "admin", 3000)
    var result = _look(look)
    assert_equal(result.kind(), Outcome.ADOPTED)
    var admin = look.rig.api.accounts.snapshot().user("admin").value().copy()
    assert_true(admin.enabled and admin.must_change and not admin.initial_void)
    assert_equal(admin.initial_expires_at.value(), NOW + 3000)
    assert_equal(admin.initial_id.value(), "id-1")
    assert_equal(admin.created_by, "coordinator")
    assert_equal(admin.created_at, NOW)
    assert_false(Bool(admin.last_login_at))
    assert_true(_verifies(look, String(PASSWORD), admin))
    assert_true(_entries(look, List[String]("user_bootstrap admin")))
    assert_true(exists(look.path()), "the file stays until the password is changed or expires")
    look.finish()


# Proves: the same file looked at again is `ALREADY_ADOPTED` and changes nothing: the accounts are equal, no commit is made, and one audit line stays.
# Catches: a tick that makes a new hash and a new audit line every minute.
def test_the_same_file_looked_at_again_changes_nothing() raises:
    var look = _Look("ia_again")
    look.put_for("id-1", "admin", 3000)
    _ = _look(look)
    var before = look.rig.api.accounts.snapshot()
    var commits = look.rig.fake.commits()
    assert_equal(_look(look).kind(), Outcome.ALREADY_ADOPTED)
    assert_true(look.rig.api.accounts.snapshot() == before)
    assert_equal(look.rig.fake.commits(), commits)
    assert_true(_entries(look, List[String]("user_bootstrap admin")))
    look.finish()


# Proves: a new id for an existing user (break-glass) gives it the new password and enables it again: enabled, must change, not void, valid to the new
# second, the new id, its last login and its maker kept, the old chosen password wrong, the file's right, another user untouched, two bootstrap lines.
# Catches: a locked-out admin who cannot be let back in, or a break-glass that also rewrites who made the user.
def test_a_new_id_for_an_existing_user_gives_it_the_new_password_and_enables_it() raises:
    var look = _Look("ia_breakglass")
    look.put(_text("id-1", "admin", "first password 1234", NOW + 100), 0o400)
    _ = _look(look)
    var chosen = look.rig.api.passwords.hash("chosen by the admin").as_str()
    look.rig.api.accounts.change(_Chose(chosen))
    look.put(_text("id-2", "admin", String(PASSWORD), NOW + 500), 0o400)
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    var held = look.rig.api.accounts.snapshot()
    var admin = held.user("admin").value().copy()
    assert_true(admin.enabled and admin.must_change and not admin.initial_void)
    assert_equal(admin.initial_expires_at.value(), NOW + 500)
    assert_equal(admin.initial_id.value(), "id-2")
    assert_equal(admin.last_login_at.value(), NOW + 5)
    assert_equal(admin.created_by, "coordinator")
    assert_false(_verifies(look, "chosen by the admin", admin))
    assert_true(_verifies(look, String(PASSWORD), admin))
    assert_true(Bool(held.user("bob")), "another user is as it was")
    assert_true(_entries(look, List[String]("user_bootstrap admin", "user_bootstrap admin")))
    look.finish()


# Proves: an expired file is deleted, voids the initial password (the expiry kept in the record) and audits the expiry after the bootstrap, and the next
# look finds no file.
# Catches: an initial password that still works after its hour, or a file that stays for ever.
def test_an_expired_file_is_deleted_voids_the_initial_password_and_audits_the_expiry() raises:
    var look = _Look("ia_expired")
    look.put_for("id-1", "admin", 3000)
    _ = _look(look)
    look.at(NOW + 3000)
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(exists(look.path()))
    var admin = look.rig.api.accounts.snapshot().user("admin").value().copy()
    assert_true(admin.initial_void)
    assert_equal(admin.initial_expires_at.value(), NOW + 3000)
    assert_true(_entries(look, List[String]("user_bootstrap admin", "initial_password_expired admin")))
    assert_equal(_look(look).kind(), Outcome.ABSENT)
    look.finish()


# Proves: a file with 10 seconds is adopted at 9 seconds and expired at 10, and then makes no user.
# Catches: an off-by-one at the deadline in either direction.
def test_a_file_one_second_before_its_deadline_is_adopted_and_at_the_deadline_it_is_not() raises:
    var look = _Look("ia_boundary")
    look.put_for("id-1", "admin", 10)
    look.at(NOW + 9)
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    var other = _Look("ia_boundary_at")
    other.put_for("id-1", "admin", 10)
    other.at(NOW + 10)
    assert_equal(_look(other).kind(), Outcome.EXPIRED)
    assert_false(Bool(other.rig.api.accounts.snapshot().user("admin")))
    look.finish()
    other.finish()


# Proves: an expired file nobody adopted is deleted, makes no user, and is audited as expired.
# Catches: a stale file that adopts an admin after its time.
def test_an_expired_file_nobody_adopted_is_deleted_makes_no_user_and_is_audited() raises:
    var look = _Look("ia_unadopted")
    look.put_for("id-1", "admin", 100)
    look.at(NOW + 5000)
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(exists(look.path()))
    assert_false(Bool(look.rig.api.accounts.snapshot().user("admin")))
    assert_true(_entries(look, List[String]("initial_password_expired admin")))
    look.finish()


# Proves: an expired file of a password already changed is deleted and touches nothing: the accounts are as they were and only the bootstrap is audited.
# Catches: an expiry that voids a password the admin chose.
def test_an_expired_file_of_a_password_already_changed_is_deleted_and_touches_nothing() raises:
    var look = _Look("ia_changed")
    look.put_for("id-1", "admin", 100)
    _ = _look(look)
    look.rig.api.accounts.change(_ChangedEdit())
    var before = look.rig.api.accounts.snapshot()
    look.at(NOW + 5000)
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(exists(look.path()))
    assert_true(look.rig.api.accounts.snapshot() == before)
    assert_true(_entries(look, List[String]("user_bootstrap admin")))
    look.finish()


# Proves: an expired file whose id the record did not adopt leaves the record alone (not void) and is deleted.
# Catches: an old file's expiry that voids the password a newer file made.
def test_an_expired_file_whose_id_the_record_did_not_adopt_leaves_the_record_alone() raises:
    var look = _Look("ia_other_id")
    look.put_for("id-1", "admin", 100)
    _ = _look(look)
    look.put_for("id-0", "admin", 50)
    look.at(NOW + 70)
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(look.rig.api.accounts.snapshot().user("admin").value().initial_void)
    assert_false(exists(look.path()))
    look.finish()


# Proves: an expired file is deleted even when its password would not pass the policy.
# Catches: a weak password in an old file that stays on disk for ever because the look refuses it first.
def test_an_expired_file_is_deleted_even_when_the_password_would_not_pass_the_policy() raises:
    var look = _Look("ia_expired_weak")
    look.put(_text("id-1", "admin", "short", NOW - 1), 0o400)
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(exists(look.path()))
    look.finish()


# Proves: a file that asks for more than `--initial-password-secs` is refused with the text in full (accounts empty, nothing audited, file stays) and the
# boundary is taken.
# Catches: a file that makes a password valid longer than the operator allowed.
def test_a_file_that_asks_for_more_than_the_setting_is_refused_and_the_boundary_is_taken() raises:
    var look = _Look("ia_too_far", 600)
    look.put_for("id-1", "admin", 601)
    assert_equal(
        _error_text(look), "--initial-admin-file: valid_until is more than --initial-password-secs (600) from now"
    )
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    assert_equal(len(_audit(look)), 0)
    assert_true(exists(look.path()))
    look.put_for("id-1", "admin", 600)
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    look.finish()


# Proves: a setting above an hour is an hour: 3601 seconds is `TOO_FAR` naming 3600, 3600 is taken.
# Catches: a flag that lifts the one-hour limit.
def test_a_setting_above_an_hour_is_an_hour() raises:
    var look = _Look("ia_cap", 7200)
    look.put_for("id-1", "admin", MAX_VALID_SECS + 1)
    var result = _look(look)
    assert_equal(result.error.value().kind, InitialAdminError.TOO_FAR)
    assert_equal(result.error.value().secs, UInt64(3600))
    look.put_for("id-1", "admin", MAX_VALID_SECS)
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    look.finish()


# Proves: a password the policy refuses is refused by the rule and never quoted: too short names the minimum, the user's own name is refused, in the
# texts in full, and the accounts stay empty.
# Catches: a password in a log line, or a weak initial password accepted.
def test_a_password_the_policy_refuses_is_refused_by_the_rule_and_never_quoted() raises:
    var look = _Look("ia_policy")
    look.put(_text("id-1", "admin", "tooshort", NOW + 100), 0o400)
    var result = _look(look)
    assert_equal(result.error.value().kind, InitialAdminError.POLICY)
    assert_equal(result.error.value().policy.kind, PolicyError.TOO_SHORT)
    assert_equal(result.error.value().policy.min, 12)
    assert_equal(String(result.error.value()), "--initial-admin-file: password: the password must be at least 12 characters")
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    look.put(_text("id-1", "administrators", "administrators", NOW + 100), 0o400)
    assert_equal(_error_text(look), "--initial-admin-file: password: the password must not be the user name")
    look.finish()


# Proves: a file that does not read is refused with the text in full that names the flag and the rule and holds no password: not TOML, an extra key, a
# missing key, a password that is a number, an id of 0 or 129 bytes or with a space, a user that is not a name or is `coordinator`, bytes that are not UTF-8,
# a file over 4096 bytes; each leaves the accounts empty and the audit empty.
# Catches: a refusal that quotes the password, or a file that is read in part.
def test_a_file_that_does_not_read_is_refused_with_text_that_holds_no_password() raises:
    var look = _Look("ia_shapes")
    var shape = String("--initial-admin-file: it is not TOML holding id, user, password and valid_until")
    var id_text = String("--initial-admin-file: id is 1 to 128 bytes of visible ASCII")
    var texts = List[String]()
    var wants = List[String]()
    texts.append("this is { not toml")
    wants.append(shape)
    texts.append(_text("a", "admin", String(PASSWORD), NOW + 9) + "other = 1\n")
    wants.append(shape)
    texts.append(String("id = \"a\"\nuser = \"admin\"\npassword = \"", PASSWORD, "\"\n"))
    wants.append(shape)
    texts.append(String("id = \"a\"\nuser = \"admin\"\npassword = 123456789012\nvalid_until = ", NOW + 9, "\n"))
    wants.append(shape)
    texts.append(_text("", "admin", String(PASSWORD), NOW + 9))
    wants.append(id_text)
    texts.append(_text("has space", "admin", String(PASSWORD), NOW + 9))
    wants.append(id_text)
    texts.append(_text(String("x") * 129, "admin", String(PASSWORD), NOW + 9))
    wants.append(id_text)
    texts.append(_text("a", "Admin", String(PASSWORD), NOW + 9))
    wants.append("--initial-admin-file: user: a token name is 1 to 32 bytes of a-z, 0-9 and -")
    texts.append(_text("a", "coordinator", String(PASSWORD), NOW + 9))
    wants.append(
        "--initial-admin-file: user: a token may not be named coordinator: the audit uses that name for changes that are not an operator's"
    )
    texts.append(String("#") * 4097)
    wants.append("--initial-admin-file: it is over 4096 bytes")
    for i in range(len(texts)):
        look.put(texts[i], 0o400)
        var why = _error_text(look)
        assert_equal(why, wants[i])
        assert_equal(why.find(String(PASSWORD)), -1)
        assert_equal(why.find("123456789012"), -1)
        assert_true(look.rig.api.accounts.snapshot().is_empty())
        remove(look.path())
    var not_utf8 = List[UInt8](0xFF, 0xFE, 0x00)
    look.put_bytes(not_utf8)
    assert_equal(_error_text(look), "--initial-admin-file: it is not UTF-8")
    remove(look.path())
    assert_equal(len(_audit(look)), 0)
    look.finish()


# Proves: no file is `ABSENT`, and a file of mode 0644 is the secret-file error of the flag (`READ`, kind `RULE`, flag `--initial-admin-file`) with no
# password in the text.
# Catches: a world-readable password file that is read all the same.
def test_no_file_is_nothing_and_a_file_of_the_wrong_mode_is_the_secret_file_error() raises:
    var look = _Look("ia_modes")
    assert_equal(_look(look).kind(), Outcome.ABSENT)
    look.put(_text("a", "admin", String(PASSWORD), NOW + 9), 0o644)
    var result = _look(look)
    var why = result.error.value().copy()
    assert_equal(why.kind, InitialAdminError.READ)
    assert_equal(why.secret.kind, SecretErrorKind.RULE)
    assert_equal(why.secret.flag, String(FLAG))
    assert_equal(String(why).find(String(PASSWORD)), -1)
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    look.finish()


# Proves: a store that cannot write the accounts (the audit is taken) leaves the file for the next look: `STORE` with `IO`, accounts empty, file there,
# and after the heal the next look adopts.
# Catches: a file deleted or a user lost because the database was away at the look.
def test_a_store_that_cannot_write_leaves_the_file_for_the_next_look() raises:
    var look = _Look("ia_store_down")
    look.put_for("id-1", "admin", 3000)
    look.rig.fake.refuse_accounts(store_failure())
    var result = _look(look)
    assert_equal(result.error.value().kind, InitialAdminError.STORE)
    assert_equal(result.error.value().store.kind, AccountsError.IO)
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    assert_true(exists(look.path()))
    look.rig.fake.heal()
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    look.finish()


# Proves: an audit that cannot be written is the look's error (`AUDIT`), the text starting `--initial-admin-file: the audit entry was not written`.
# Catches: a user made with no audit line.
def test_an_audit_that_cannot_be_written_is_an_error_of_the_look() raises:
    var look = _Look("ia_audit_down")
    look.put_for("id-1", "admin", 3000)
    look.rig.fake.refuse_lines(audit_failure())
    var result = _look(look)
    assert_equal(result.error.value().kind, InitialAdminError.AUDIT)
    assert_true(String(result.error.value()).startswith("--initial-admin-file: the audit entry was not written"))
    look.finish()


# Proves: a bootstrap whose audit failed once leaves no user, and the next look makes the user and audits once: one `user_bootstrap` in all.
# Catches: a user made without the line, or a line written twice.
def test_a_bootstrap_whose_audit_failed_once_is_audited_by_the_next_look() raises:
    var look = _Look("ia_audit_once")
    look.put_for("id-1", "admin", 3000)
    look.rig.fake.refuse_lines(audit_failure())
    assert_equal(_look(look).error.value().kind, InitialAdminError.AUDIT)
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    look.rig.fake.heal()
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    assert_equal(_look(look).kind(), Outcome.ALREADY_ADOPTED)
    assert_true(_entries(look, List[String]("user_bootstrap admin")))
    look.finish()


# Proves: an expired file that is gone by the time it is deleted (another look took it) still ends `EXPIRED`: not-found counts as deleted.
# Catches: two coordinators looking at one file whose second look fails on a file already deleted.
def test_an_expired_file_that_is_already_gone_when_deleted_is_deleted() raises:
    var look = _Look("ia_gone")
    look.put_for("id-1", "admin", 100)
    look.at(NOW + 500)
    var file = read_file(look.path()).value().copy()
    remove(look.path())
    assert_equal(expire_file(look.rig.api, file).kind, Outcome.EXPIRED)
    look.finish()


# Proves: an expired file whose record cannot be voided stays for the next look (`STORE` with `IO`, file there), and after the heal the record is void
# and the file is gone.
# Catches: a file deleted before the void, which would leave a live initial password.
def test_an_expired_file_whose_record_cannot_be_voided_stays_for_the_next_look() raises:
    var look = _Look("ia_void_fails")
    look.put_for("id-1", "admin", 100)
    _ = _look(look)
    look.at(NOW + 500)
    look.rig.fake.fail()
    var result = _look(look)
    assert_equal(result.error.value().kind, InitialAdminError.STORE)
    assert_equal(result.error.value().store.kind, AccountsError.IO)
    assert_true(exists(look.path()), "the file is deleted only after the void")
    look.rig.fake.heal()
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_true(look.rig.api.accounts.snapshot().user("admin").value().initial_void)
    assert_false(exists(look.path()))
    look.finish()


# Proves: an expiry that cannot be audited leaves the file for the next look (`AUDIT`), and after the heal the look ends `EXPIRED` with one
# `initial_password_expired` line and no file.
# Catches: an expiry with no audit line, or one written twice.
def test_an_expiry_that_cannot_be_audited_leaves_the_file_for_the_next_look() raises:
    var look = _Look("ia_expiry_audit_down")
    look.put_for("id-1", "admin", 100)
    look.at(NOW + 500)
    look.rig.fake.refuse_lines(audit_failure())
    assert_equal(_look(look).error.value().kind, InitialAdminError.AUDIT)
    assert_true(exists(look.path()))
    look.rig.fake.heal()
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(exists(look.path()))
    assert_true(_entries(look, List[String]("initial_password_expired admin")))
    look.finish()


# Proves: an expired file in a directory that cannot be written stays and the error says so (`DELETE`, text `--initial-admin-file: the expired file was not
# deleted: permission denied`), and the expiry was already audited. Skipped, with its reason printed, as root.
# Catches: an expired password file that stays on disk with no word of it.
def test_an_expired_file_in_a_directory_that_cannot_be_written_stays_and_the_error_says_so() raises:
    if _skip_as_root():
        return
    var look = _Look("ia_delete_fails")
    look.put_for("id-1", "admin", 100)
    look.at(NOW + 500)
    fchmodat(at_cwd(), look.dir, 0o500)
    var result = _look(look)
    fchmodat(at_cwd(), look.dir, 0o700)
    assert_equal(result.error.value().kind, InitialAdminError.DELETE)
    assert_equal(String(result.error.value()), "--initial-admin-file: the expired file was not deleted: permission denied")
    assert_true(exists(look.path()))
    assert_true(_entries(look, List[String]("initial_password_expired admin")))
    look.finish()


# Proves: an `InitialAdmin` holds its path and at most an hour whatever is asked, and prints `InitialAdmin { max_secs: 3600, .. }` with nothing of the
# file in it.
# Catches: a path or a password in a log through a debug print, or a limit above the hour.
def test_an_initial_admin_holds_its_path_and_an_hour_at_most_and_prints_nothing_of_the_file() raises:
    var long = InitialAdmin("a-path", 7200)
    assert_equal(long.max_secs, MAX_VALID_SECS)
    assert_equal(String(long), "InitialAdmin { max_secs: 3600, .. }")
    assert_equal(InitialAdmin("a-path", 10).max_secs, UInt64(10))
    assert_equal(String(InitialAdmin("a-path")), "InitialAdmin { max_secs: 3600, .. }")


# Proves: an `Api` without the flag looks at nothing (`ABSENT`, no file read), and with it acts (`ADOPTED`, the user exists).
# Catches: a coordinator that reads a file nobody asked it to.
def test_a_coordinator_without_the_flag_looks_at_nothing_and_with_it_acts() raises:
    var plain = ApiRig()
    assert_false(Bool(plain.api.initial_admin))
    assert_equal(adopt_initial_admin(plain.api).kind, Outcome.ABSENT)
    var look = _Look("ia_coordinator")
    look.put_for("id-1", "admin", 100)
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    assert_true(Bool(look.rig.api.accounts.snapshot().user("admin")))
    look.finish()


# Proves: the ticker's sequence of looks: no file does nothing, a bad file is refused and the next look goes on, a good file is adopted at the next look
# and the one after does nothing more, and when the hour passes the file is deleted and the password void.
# Catches: a tick that stops at the first bad file, or that adopts twice.
def test_the_tick_applies_a_file_that_appears_and_refuses_one_that_is_bad_without_stopping() raises:
    var look = _Look("ia_tick")
    assert_equal(_look(look).kind(), Outcome.ABSENT)
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    look.put("not toml {", 0o400)
    assert_true(Bool(_look(look).error))
    assert_true(look.rig.api.accounts.snapshot().is_empty())
    look.put(_text("id-1", "admin", String(PASSWORD), NOW + 3000), 0o400)
    assert_equal(_look(look).kind(), Outcome.ADOPTED)
    assert_true(Bool(look.rig.api.accounts.snapshot().user("admin")))
    assert_equal(_look(look).kind(), Outcome.ALREADY_ADOPTED)
    look.at(NOW + 3000)
    assert_equal(_look(look).kind(), Outcome.EXPIRED)
    assert_false(exists(look.path()))
    assert_true(look.rig.api.accounts.snapshot().user("admin").value().initial_void)
    look.finish()


# Proves: the file a password came from is deleted by its user and id, and a second call with the file gone is no error; an `Api` with no initial admin
# does nothing.
# Catches: a password change that leaves the file whose expiry would void it.
def test_the_file_a_password_came_from_is_deleted_by_its_user_and_id() raises:
    var look = _Look("ia_delete_adopted")
    look.put_for("id-1", "admin", 3000)
    delete_if_adopted(look.rig.api, "admin", "id-1")
    assert_false(exists(look.path()))
    delete_if_adopted(look.rig.api, "admin", "id-1")
    var plain = ApiRig()
    delete_if_adopted(plain.api, "admin", "id-1")
    look.finish()


# Proves: a file of another user or another id stays when a password changes.
# Catches: a password change that deletes a file made for someone else.
def test_a_file_of_another_user_or_another_id_stays_when_a_password_changes() raises:
    var look = _Look("ia_delete_other")
    look.put_for("id-2", "admin", 3000)
    delete_if_adopted(look.rig.api, "admin", "id-1")
    assert_true(exists(look.path()), "another id")
    delete_if_adopted(look.rig.api, "other", "id-2")
    assert_true(exists(look.path()), "another user")
    look.finish()


# Proves: a file that does not read (mode 0644) is an error of the deletion (`READ`) and stays.
# Catches: a password change that is silent about a file it could not judge.
def test_a_file_that_does_not_read_is_an_error_of_the_deletion_and_stays() raises:
    var look = _Look("ia_delete_unreadable")
    look.put(_text("id-1", "admin", String(PASSWORD), NOW + 3000), 0o644)
    var kind = UInt8(255)
    try:
        delete_if_adopted(look.rig.api, "admin", "id-1")
    except e:
        kind = e.kind
    assert_equal(kind, InitialAdminError.READ)
    assert_true(exists(look.path()))
    look.finish()


# Proves: a file that cannot be deleted says so when a password changes (`DELETE`, permission denied) and stays. Skipped, with its reason printed, as root.
# Catches: a password change that reports success while the file that voids it stays.
def test_a_file_that_cannot_be_deleted_says_so_when_a_password_changes() raises:
    if _skip_as_root():
        return
    var look = _Look("ia_delete_adopted_fails")
    look.put_for("id-1", "admin", 3000)
    fchmodat(at_cwd(), look.dir, 0o500)
    var text = String()
    var kind = UInt8(255)
    try:
        delete_if_adopted(look.rig.api, "admin", "id-1")
    except e:
        kind = e.kind
        text = String(e)
    fchmodat(at_cwd(), look.dir, 0o700)
    assert_equal(kind, InitialAdminError.DELETE)
    assert_equal(text, "--initial-admin-file: the expired file was not deleted: permission denied")
    assert_true(exists(look.path()))
    look.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
