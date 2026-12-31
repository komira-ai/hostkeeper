# =============================================================================
# ssh_setup.mojo -- the daemon sets sshd up to trust the coordinator's SSH user CA (`ssh-v1`).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ssh_setup.rs: the `SshSink` of the heartbeat loop, on a Linux host over `SystemHost` and
# on a Mac over `MacHost`; the steps are the same, and what differs is behind `SshHost`.
#
# A record (`PushedSsh`) is taken up when its generation differs from the one the daemon last took up, or when the files of an
# applied record are no longer what it asks for (a drift is put right, nothing else is re-run); a record that was refused is taken
# up again at its next generation or when the daemon starts. Taking one up adds trust and removes none, by the design's eight rules:
#
#   1. Only the drop-in, the CA keys, the principals file of the login user and the revoked list are written (`ssh_files`);
#      nothing of sshd's own is.
#   2. The drop-in is checked with `sshd -t` in a place no configuration includes, before any file is written.
#   3. `sshd -T` is read for the login user and every account with keys before the change and after it: the login user must be
#      able to log in by certificate alone and its trust files must be the drop-in's; every other account's settings must be what
#      they were (`ssh_effective`). A failure puts the files back.
#   4. A reload (never a restart) follows a change, and the first record applied since the daemon started, and then a connection
#      reads the banner; without one the files are put back and sshd reloaded again. Under socket activation the reload is the
#      triggered service's, when the socket hands its connections to one listener that runs (`SshHost.reload`); a Mac's sshd, which
#      launchd starts per connection, has no reload, only the check.
#   5. Passwords stay as found, unless the record says `off` and every account with a password has a key path too (or is the login
#      user). A Mac has no shadow file to read, so `off` is `unsupported` there and nothing is written.
#   6. A stopped sshd is started and a disabled unit enabled (a Mac's Remote Login is loaded with `launchctl`, `remote_login` in
#      the detail when that fails); nothing is stopped, and the unit that listens is never switched.
#   7. `enabled = false` removes the files and reloads; sshd is left running (a Mac's Remote Login stays on).
#   8. An allow or deny list that excludes the login user stops the setup before any change.
#
# Deviations from the Rust:
#   * `SshSink.apply` takes `mut self` here, so the setup holds what it keeps between heartbeats (the Rust `Held`) as plain fields
#     and needs no `Mutex`; the Rust `Arc<dyn SshHost>` and `Arc<dyn Log>` are the generic parameters `H` and `L`, owned.
#   * The Rust `BTreeMap` of the other accounts' settings is two lists in the order of the names (a name seen twice keeps its last
#     settings, as `BTreeMap::insert`); the `verify` closure of `put` is passed as the arguments `verify` needs.
#   * The detail of a `Taken` is a `String` (the Rust `&'static str`), as `Refused.detail` is.
#   * A failed look at a path (`is_file`, `exists`) is "not there", as the Rust `Path::is_file` and `Path::exists` answer.
# =============================================================================

from hostkeeper_daemon._sys import stat_follow
from hostkeeper_daemon.alerts import Log
from hostkeeper_steps._sys import unlink_if_there
from libc.path_calls import FileKind

from hostkeeper_daemon_ssh.link_seam import PASSWORD_OFF, PushedSsh, SshReport, SshSink
from hostkeeper_daemon_ssh.ssh_effective import Failing, Ours, PASSWORD_KEYWORDS, Settings
from hostkeeper_daemon_ssh.ssh_effective import Effective
from hostkeeper_daemon_ssh.ssh_files import Plan, Refused, Snapshot, SshPaths, SshState, Wanted
from hostkeeper_daemon_ssh.ssh_files import current, install, render_drop_in, uninstall, write
from hostkeeper_daemon_ssh.ssh_files import plan as plan_for
from hostkeeper_daemon_ssh.ssh_files import wanted as wanted_files
from hostkeeper_daemon_ssh.ssh_host import SshAccount, SshHost, SshdUnit, UnitError


struct Taken(Copyable, Movable):
    """A record taken up, and what came of it."""

    var generation: UInt64
    """The record's generation."""
    var state: SshState
    """What the record came to."""
    var detail: String
    """The detail of a refusal; empty when it was applied or disabled."""

    def __init__(out self, generation: UInt64, state: SshState, detail: String):
        """A record at `generation` that came to `state` with `detail`."""
        self.generation = generation
        self.state = state
        self.detail = detail


struct _Others(Movable):
    """The auth settings of the accounts with keys but the login user, by name, in the order of the names."""

    var names: List[String]
    var settings: List[Settings]

    def __init__(out self):
        self.names = List[String]()
        self.settings = List[Settings]()

    def record(mut self, name: String, var settings: Settings):
        # `BTreeMap::insert`: sorted by name, a name seen again replaces its settings.
        var at = 0
        while at < len(self.names) and self.names[at] < name:
            at += 1
        if at < len(self.names) and self.names[at] == name:
            self.settings[at] = settings^
            return
        self.names.insert(at, name)
        self.settings.insert(at, settings^)


struct SshSetup[H: SshHost, L: Log](SshSink, Movable):
    """The daemon's sshd setup."""

    var host: Self.H
    """The sshd host."""
    var paths: SshPaths
    """Where the files are written."""
    var owner: UInt32
    """The user the files are written as."""
    var log: Self.L
    """Where the setup says what it did."""
    var taken: Optional[Taken]
    """The last record taken up, whatever it came to."""
    var fingerprints: List[String]
    """The host key fingerprints read after the last record."""
    var serials: Optional[List[UInt64]]
    """The serials the revoked list holds, when it was written by this setup."""
    var login_user: Optional[String]
    """The login user the last enabled record was planned for: the record's own, or the one the host resolved when it named none."""
    var listener_read: Bool
    """Whether a record was applied since the daemon started, so the listening sshd has read the files."""

    def __init__(out self, var host: Self.H, paths: SshPaths, owner: UInt32, var log: Self.L):
        """The setup of `host`, writing `paths` as the user `owner`, saying what it did in `log`."""
        self.host = host^
        self.paths = paths.copy()
        self.owner = owner
        self.log = log^
        self.taken = None
        self.fingerprints = List[String]()
        self.serials = None
        self.login_user = None
        self.listener_read = False

    def _effective(self, user: String) raises Refused -> Effective:
        """The effective configuration for `user`."""
        try:
            return self.host.effective(user)
        except:
            raise Refused(SshState.CONFIG_INVALID, "sshd_config")

    def _others(self, accounts: List[SshAccount], login: String) raises Refused -> _Others:
        """The auth settings of every account with keys but the login user, by name."""
        var recorded = _Others()
        for account in accounts:
            if account.keyed and account.name != login:
                recorded.record(account.name, self._effective(account.name).auth_settings())
        return recorded^

    def _serials_are(self, serials: List[UInt64]) -> Bool:
        """Whether the revoked list this setup wrote holds `serials`."""
        if not self.serials:
            return False
        return self.serials.value() == serials

    def _verify(self, plan: Plan, before: _Others) raises Refused:
        """What rule 3 requires of the effective configuration after the change."""
        var login = self._effective(plan.login_user)
        var principals = self.paths.principals_template()
        var expanded = self.paths.principals(plan.login_user)
        var ours = Ours(self.paths.ca_keys(), principals, expanded, self.paths.revoked())
        try:
            login.cert_login(plan.login_user, Optional[Ours](ours^))
        except failing:
            var state = SshState.SHADOWED_BY_STOCK if failing.is_shadowed() else SshState.CERT_LOGIN_NOT_POSSIBLE
            raise Refused(state, failing.keyword)
        if plan.passwords_off:
            for keyword in PASSWORD_KEYWORDS():
                var first = login.first(keyword)
                if not (first and first.value() == "no"):
                    raise Refused(SshState.SHADOWED_BY_STOCK, keyword.copy())
        for i in range(len(before.names)):
            # The password keywords are the one setting the drop-in may change (rule 5).
            var now = self._effective(before.names[i]).auth_settings()
            var was = before.settings[i].copy()
            for keyword in PASSWORD_KEYWORDS():
                now.remove(keyword)
                was.remove(keyword)
            if now != was:
                raise Refused(SshState.RELOAD_FAILED, "account_settings")
        try:
            self.host.banner(login.listening())
        except:
            raise Refused(SshState.RELOAD_FAILED, "banner")

    def _enable(mut self, access: PushedSsh) raises Refused:
        """Takes up an enabled record."""
        var login_user = self.host.prepare(access.login_user, access.password_auth == PASSWORD_OFF)
        var plan = plan_for(access.with_login_user(login_user))
        self.login_user = Optional[String](plan.login_user.copy())
        var unit: SshdUnit
        try:
            unit = self.host.unit()
        except why:
            if why == UnitError.MISSING:
                raise Refused(SshState.SSHD_MISSING, "unit")
            elif why == UnitError.MASKED:
                raise Refused(SshState.UNSUPPORTED, "unit_masked")
            else:
                raise Refused(SshState.UNSUPPORTED, "service_manager")
        var login = self._effective(plan.login_user)
        var groups = self.host.groups(plan.login_user)
        var excluded = login.excluded(plan.login_user, groups)
        if excluded:
            raise Refused(SshState.BLOCKED_BY_ALLOW_LIST, excluded.value())
        try:
            login.cert_login(plan.login_user, None)
        except failing:
            raise Refused(SshState.CERT_LOGIN_NOT_POSSIBLE, failing.keyword)
        var accounts = self.host.accounts()
        var before = self._others(accounts, plan.login_user)
        if plan.passwords_off:
            for account in accounts:
                if account.password and not account.keyed and account.name != plan.login_user:
                    raise Refused(SshState.WOULD_LOCK_OUT, "account_without_key")
        var step = String("remote_login") if unit.kind == SshdUnit.LAUNCHD else String("start")
        try:
            self.host.start(unit)
        except:
            raise Refused(SshState.RELOAD_FAILED, step)
        var revoked = Optional[List[UInt8]]()
        if not (self._serials_are(plan.serials) and self._is_file(self.paths.revoked())):
            try:
                revoked = Optional[List[UInt8]](self.host.revocations(plan.ca_keys, plan.serials))
            except:
                raise Refused(SshState.CONFIG_INVALID, "revocations")
        var files = wanted_files(self.paths, plan, revoked^)
        self._check_candidate(plan)
        var snapshot = Snapshot.of(self.paths)
        # Until a record is applied after the daemon starts, a reload follows even when no file changes: the files may have been
        # written by an earlier start that did not reload (or stopped before it did), and sshd -T reads the files, not what the
        # listening sshd holds. A record refused before this point does not count.
        var first = not self.listener_read
        self._put(files, unit, snapshot, first, plan, before)
        self.serials = Optional[List[UInt64]](plan.serials.copy())
        self.listener_read = True

    def _is_file(self, path: String) -> Bool:
        """Whether `path` leads to a regular file."""
        try:
            var found = stat_follow(path)
            return Bool(found) and found.value().kind == FileKind.REGULAR
        except:
            return False

    def _exists(self, path: String) -> Bool:
        """Whether `path` leads to anything."""
        try:
            return Bool(stat_follow(path))
        except:
            return False

    def _check_candidate(self, plan: Plan) raises Refused:
        """`sshd -t` over the drop-in, written where no configuration includes it."""
        var candidate = self.paths.candidate()
        var bytes = render_drop_in(self.paths, plan.passwords_off)
        var checked = True
        try:
            _ = write(candidate, bytes, self.owner)
            self.host.check_config(candidate)
        except:
            checked = False
        try:
            _ = unlink_if_there(candidate)
        except:
            pass
        if not checked:
            raise Refused(SshState.CONFIG_INVALID, "sshd_t")

    def _put(
        self,
        files: Wanted,
        unit: SshdUnit,
        snapshot: Snapshot,
        always: Bool,
        plan: Plan,
        before: _Others,
    ) raises Refused:
        """Installs `files`, reloads when something changed or `always` is set, and verifies; any failure puts `snapshot` back and reloads again."""
        try:
            var changed: Bool
            try:
                changed = install(self.paths, files, self.owner)
            except:
                raise Refused(SshState.CONFIG_INVALID, "write")
            if changed or always:
                try:
                    self.host.reload(unit)
                except:
                    raise Refused(SshState.RELOAD_FAILED, "reload")
            self._verify(plan, before)
        except refused:
            self._roll_back(snapshot, unit)
            raise refused^

    def _roll_back(self, snapshot: Snapshot, unit: SshdUnit):
        """Puts the files of `snapshot` back and has sshd read them."""
        try:
            snapshot.restore(self.owner, self.paths)
        except why:
            self.log.line("error: ssh: " + String(why))
        try:
            self.host.reload(unit)
        except why:
            self.log.line("error: ssh: sshd is not reloaded after the files were put back: " + String(why))

    def _disable(mut self) raises Refused:
        """Takes up a record that turns the setup off."""
        var unit = Optional[SshdUnit]()
        try:
            unit = Optional[SshdUnit](self.host.unit())
        except:
            pass
        var snapshot = Snapshot.of(self.paths)
        var changed: Bool
        try:
            changed = uninstall(self.paths)
        except:
            raise Refused(SshState.CONFIG_INVALID, "write")
        self.serials = None
        if not changed or not unit:
            return
        var found = unit.take()
        try:
            try:
                self.host.reload(found)
            except:
                raise Refused(SshState.RELOAD_FAILED, "reload")
            var at = self._effective("root").listening()
            try:
                self.host.banner(at)
            except:
                raise Refused(SshState.RELOAD_FAILED, "banner")
        except refused:
            self._roll_back(snapshot, found)
            raise refused^

    def _drifted(self, access: PushedSsh) -> Bool:
        """Whether the files of the held record are what it asks for, planned for the login user the apply used (the host's choice when the record names none)."""
        if not self.taken:
            return False
        var state = self.taken.value().state
        if state == SshState.APPLIED and access.enabled:
            if not self.login_user:
                return False
            try:
                var plan = plan_for(access.with_login_user(self.login_user.value()))
                var files = wanted_files(self.paths, plan, None)
                return not (current(self.paths, files) and self._serials_are(plan.serials))
            except:
                return False
        if state == SshState.DISABLED and not access.enabled:
            return self._exists(self.paths.drop_in())
        return False

    def report(self) -> Optional[SshReport]:
        """The last record taken up, with its outcome and the host key fingerprints; `None` before the first."""
        if not self.taken:
            return None
        ref taken = self.taken.value()
        return Optional[SshReport](
            SshReport(taken.generation, String(taken.state.as_str()), self.fingerprints.copy(), taken.detail)
        )

    def apply(mut self, access: PushedSsh):
        """Takes up `access` when its generation is new or its files drifted; says what came of it in the log."""
        var same = False
        if self.taken:
            same = self.taken.value().generation == access.generation
        if same and not self._drifted(access):
            return
        var state = SshState.APPLIED
        var detail = String()
        try:
            if access.enabled:
                self._enable(access)
            else:
                self._disable()
                state = SshState.DISABLED
        except refused:
            state = refused.state
            detail = refused.detail.copy()
        self.taken = Optional[Taken](Taken(access.generation, state, detail))
        self.fingerprints = self.host.host_key_fingerprints()
        var note = String() if detail.byte_length() == 0 else " (" + detail + ")"
        var level = String() if state == SshState.APPLIED or state == SshState.DISABLED else String("error: ")
        self.log.line(level + "ssh generation " + String(access.generation) + ": " + state.as_str() + note)
