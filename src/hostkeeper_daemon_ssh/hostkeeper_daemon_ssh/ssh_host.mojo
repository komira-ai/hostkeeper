# =============================================================================
# ssh_host.mojo -- the host the daemon sets sshd up on, behind a port: the sshd unit, `sshd -t` and `sshd -T`, the accounts and
# their groups, sshd's host keys and the list of revoked serials.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/ssh_host.rs (docs/design/ssh-through-coordinator.md section 3). `SystemHost` is the
# real host of a Linux host, over the process port of `hostkeeper_observe` (`systemctl`, `sshd`, `ssh-keygen`, `id`) and the
# files of `/etc`; `ssh_host_mac.MacHost` is a Mac's, which reuses its `sshd`, `ssh-keygen` and `id` steps. The setup's tests
# script the port. Nothing here stops a unit or edits a file of sshd's own: the one change `SshHost.start` makes is to enable a
# disabled unit and start a stopped one. The banner check is `banner.read_banner`.
#
# Deviations from the Rust:
# - `Duration`s are milliseconds (`RUN_DEADLINE_MS`, `BANNER_WAIT_MS`); paths are `String`s; the `Arc<dyn CommandRunner>` is a
#   type parameter `R` of `SystemHost` (the runner is a handle, so a copy of the host shares its runner).
# - The enums with data are structs with a `kind` and comptime constants (`SshdUnit`, `UnitError`); `SshdUnit` writes the Rust
#   `Debug` text.
# - A `Result<_, String>` is `raises String`, and `Result<_, UnitError>` is `raises UnitError`; the Rust `?` on a `UnitError` is
#   a plain call that raises it.
# - `fs::write` of the work directory is `write_plain` of hostkeeper_daemon (mode 0666 less the umask, truncating), `create_dir_all`
#   is `mkdir_p`, `remove_dir_all` is `remove_tree` (a link is never followed), and the privilege separation directory is made by
#   `mkdir_mode`, which says `File exists (os error 17)` where `DirBuilder` raced a creation.
# - The standard output of a program is read lossily as UTF-8, as `String::from_utf8_lossy`; text is split with `lines` and
#   `split` of the house text helpers, which match `str::lines` and `split_whitespace`.
# =============================================================================

from hostkeeper_config import debug_str
from libc.path_calls import FileKind

from hostkeeper_daemon._sys import mkdir_mode, stat_follow, write_plain
from hostkeeper_install._text import lines
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_steps._sys import IoError, join, list_names, mkdir_p, read_file, read_text, remove_tree
from hostkeeper_steps._text import utf8_lossy

from hostkeeper_daemon_ssh.banner import read_banner
from hostkeeper_daemon_ssh.ssh_effective import Effective, Listen
from hostkeeper_daemon_ssh.ssh_files import Refused

comptime SOCKET = "ssh.socket"
"""The socket unit `SshdUnit.socket()` is."""

comptime RUN_DEADLINE_MS: UInt64 = 20000
"""The longest a program of the host is given."""

comptime BANNER_WAIT_MS: UInt64 = 5000
"""The longest the banner check waits to connect and to read."""


struct SshdUnit(Copyable, Equatable, Movable, Writable):
    """The unit that runs sshd."""

    comptime SERVICE: Int = 0
    """A service unit, by name: reloaded when its configuration changes."""
    comptime SOCKET: Int = 1
    """The socket unit `ssh.socket` is the active one. With `Accept=yes` sshd is started per connection and reads its
    configuration then; with `Accept=no` (Debian's and Ubuntu's default) the first connection starts the service the socket
    triggers, which then listens like any service and reads its configuration only at a reload, so a reload reloads that service
    when it runs (`SshHost.reload`)."""
    comptime LAUNCHD: Int = 2
    """A Mac's Remote Login: launchd starts sshd per connection, so as with a socket there is nothing to reload, and starting it
    is the `launchctl` ensure step of the design."""
    var kind: Int
    """Which unit this is."""
    var name: String
    """The name of a `SERVICE` unit; empty for the others."""

    def __init__(out self, kind: Int, name: String):
        self.kind = kind
        self.name = name.copy()

    @staticmethod
    def service(name: String) -> Self:
        """The service unit `name`."""
        return Self(Self.SERVICE, name)

    @staticmethod
    def socket() -> Self:
        """The socket unit."""
        return Self(Self.SOCKET, String())

    @staticmethod
    def launchd() -> Self:
        """A Mac's Remote Login."""
        return Self(Self.LAUNCHD, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Service("ssh.service")`, `Socket`, `Launchd`."""
        if self.kind == Self.SERVICE:
            writer.write("Service(", debug_str(self.name), ")")
        elif self.kind == Self.SOCKET:
            writer.write("Socket")
        else:
            writer.write("Launchd")


@fieldwise_init
struct UnitError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why there is no unit to use."""

    var kind: Int
    """Which reason this is."""

    comptime MISSING = UnitError(0)
    """Neither `ssh.service` nor `sshd.service` is known to the service manager."""
    comptime NO_MANAGER = UnitError(1)
    """The service manager cannot be asked (no `systemctl`, or it fails)."""
    comptime MASKED = UnitError(2)
    """The unit is masked: the daemon does not unmask what an operator masked."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `Missing`, `NoManager`, `Masked`."""
        if self.kind == 0:
            writer.write("Missing")
        elif self.kind == 1:
            writer.write("NoManager")
        else:
            writer.write("Masked")


@fieldwise_init
struct SshAccount(Copyable, Equatable, Movable):
    """One account of the host that matters to the lockout rule (the Rust `ssh_host::Account`)."""

    var name: String
    """The account's name."""
    var keyed: Bool
    """Its home has a non-empty `authorized_keys`."""
    var password: Bool
    """It has a login shell and a usable password hash (or its hash cannot be read)."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.keyed == other.keyed and self.password == other.password

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait SshHost(Deinitable, Movable):
    """The host, as the sshd setup needs it."""

    def prepare(self, requested: String, passwords_off: Bool) raises Refused -> String:
        """What the host must hold before anything is written, and the account that takes the certificates: `requested` (the
        record's login user, possibly empty) or the host's own pick for an empty one. `passwords_off` is whether the record asks to
        turn passwords off. A Linux host holds nothing and answers `requested`; a Mac checks its `Include`, picks its administrator
        and checks the access group. Raises the state the setup ends in, with its detail, when the host cannot take the access."""
        ...

    def unit(self) raises UnitError -> SshdUnit:
        """The unit that runs sshd, found without changing anything; raises why there is none."""
        ...

    def start(self, unit: SshdUnit) raises String:
        """Enables the unit when it is disabled and starts it when it is stopped; stops nothing. On a Mac, loads Remote Login's job
        if it is not loaded. Raises what failed."""
        ...

    def reload(self, unit: SshdUnit) raises String:
        """Has sshd read its configuration again, keeping established sessions: a service is reloaded; for a socket, the service it
        triggers when the socket hands every connection to one listener (`Accept=no`) and that service runs, else nothing; nothing
        for launchd. Raises what failed."""
        ...

    def check_config(self, candidate: String) raises String:
        """`sshd -t` over the configuration file `candidate`; raises what sshd said or how it ended."""
        ...

    def effective(self, user: String) raises String -> Effective:
        """The effective configuration for a login of `user` from the loopback; raises what failed: the configuration does not
        parse, or sshd cannot run."""
        ...

    def groups(self, user: String) -> List[String]:
        """The groups `user` belongs to; empty when they cannot be read."""
        ...

    def banner(self, address: Listen) raises String:
        """Connects to sshd at `address` and reads its banner; raises why no banner came."""
        ...

    def accounts(self) -> List[SshAccount]:
        """Every account with a key path or a password path."""
        ...

    def host_key_fingerprints(self) -> List[String]:
        """The `SHA256:` fingerprints of sshd's host keys, sorted by file name."""
        ...

    def revocations(self, ca_keys: List[String], serials: List[UInt64]) raises String -> List[UInt8]:
        """The bytes of the `RevokedKeys` file that revokes `serials` of certificates of any of `ca_keys`: empty for no serial.
        Raises what failed."""
        ...


@fieldwise_init
struct Tools(Copyable, Movable):
    """Where the real host's programs and files are."""

    var systemctl: String
    """`systemctl`; empty on a Mac, which has none."""
    var sshd: String
    """`sshd`."""
    var ssh_keygen: String
    """`ssh-keygen`."""
    var id: String
    """`id`."""
    var etc: String
    """`/etc`: `passwd`, `shadow` and `ssh/ssh_host_*_key.pub` are read from it."""
    var work: String
    """A directory the list of revoked serials is built in, made and removed each time."""
    var privsep: String
    """sshd's privilege separation directory, which `sshd -t` and `sshd -T` refuse to run without; made (root's, mode 0755) before
    either runs when it is missing, as OpenSSH's own unit makes it (`RuntimeDirectory=sshd`) before it starts sshd. Empty on a Mac,
    whose sshd uses `/var/empty`, which the system holds."""

    @staticmethod
    def linux() -> Self:
        """The places of a Linux host."""
        return Self(
            "/usr/bin/systemctl",
            "/usr/sbin/sshd",
            "/usr/bin/ssh-keygen",
            "/usr/bin/id",
            "/etc",
            "/etc/ssh/hostkeeper/.krl-work",
            "/run/sshd",
        )

    @staticmethod
    def macos() -> Self:
        """The places of a Mac: the same `sshd`, `ssh-keygen`, `id`, `/etc` and work directory, and no `systemctl`."""
        var tools = Self.linux()
        tools.systemctl = String()
        tools.privsep = String()
        return tools^


struct _Props(Copyable, Movable):
    """What `systemctl show` said of a unit."""

    var loaded: Bool
    """Its load state is `loaded`."""
    var masked: Bool
    """Its load state is `masked`."""
    var active: Bool
    """Its active state is `active`."""
    var disabled: Bool
    """Its unit file state is `disabled`."""

    def __init__(out self, loaded: Bool, masked: Bool, active: Bool, disabled: Bool):
        self.loaded = loaded
        self.masked = masked
        self.active = active
        self.disabled = disabled


struct _Ran(Copyable, Movable):
    """How a program that ran ended."""

    var ran: Bool
    """Whether the program ran at all."""
    var code: Optional[Int32]
    """Its exit code; none for a signal."""
    var stdout: String
    """What it printed, read lossily."""

    def __init__(out self, ran: Bool, code: Optional[Int32], var stdout: String):
        self.ran = ran
        self.code = code.copy()
        self.stdout = stdout^

    def exited_ok(self) -> Bool:
        """Whether the program ran and exited 0."""
        return self.ran and Bool(self.code) and self.code.value() == 0


def _file_name(path: String) -> String:
    """The last part of `path`: `Path::file_name`, empty for a path that has none."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return path.copy()
    return String(path[byte = cut + 1 :])


struct SystemHost[R: CommandRunner](Copyable, Movable, SshHost):
    """The real host: programs through a `CommandRunner`, files through the filesystem."""

    var runner: Self.R
    """The process port."""
    var tools: Tools
    """Where the programs and files are."""

    def __init__(out self, var runner: Self.R, var tools: Tools):
        self.runner = runner^
        self.tools = tools^

    def _run(self, program: String, args: List[String]) -> _Ran:
        """Runs `program` with `args`; its exit code and standard output when it ran."""
        var argv = List[String]()
        argv.append(program.copy())
        for arg in args:
            argv.append(arg.copy())
        try:
            var output = self.runner.run(argv, RUN_DEADLINE_MS)
            return _Ran(True, output.exit_code, utf8_lossy(Span(output.stdout)))
        except:
            return _Ran(False, Optional[Int32](), String())

    def _privsep(self) raises String:
        """Makes sshd's privilege separation directory when it is missing (`Tools.privsep`); nothing on a host that names none,
        and nothing to one that is there."""
        var dir = self.tools.privsep
        if dir.byte_length() == 0:
            return
        try:
            var found = stat_follow(dir)
            if found and found.value().kind == FileKind.DIRECTORY:
                return
            if not mkdir_mode(dir, 0o755):
                raise IoError.os(17)
        except e:
            raise "sshd's privilege separation directory: " + String(e)

    def _succeed(self, program: String, args: List[String]) raises String -> String:
        """Runs `program` and says what failed unless it exits 0."""
        var name = _file_name(program)
        var done = self._run(program, args)
        if not done.ran:
            raise name + " could not be run"
        if done.exited_ok():
            return done.stdout.copy()
        var how = String("a signal")
        if done.code:
            how = "exit " + String(done.code.value())
        raise name + " ended with " + how

    def _socket_listeners(self) raises String -> List[String]:
        """The services `SOCKET` hands its connections to as one listener: what it triggers when its `Accept` is `no`, none when
        it is `yes` (sshd is then started per connection)."""
        var args: List[String] = ["show", "-p", "Accept,Triggers", String(SOCKET)]
        var text = self._succeed(self.tools.systemctl, args)
        if property(text, "Accept") == "yes":
            return List[String]()
        var out = List[String]()
        for word in property(text, "Triggers").split():
            out.append(String(word))
        return out^

    def _show(self, unit: String) raises UnitError -> _Props:
        """What `systemctl show` says of `unit`; `NO_MANAGER` when it cannot be asked."""
        var args: List[String] = ["show", "-p", "LoadState,ActiveState,UnitFileState", unit.copy()]
        var done = self._run(self.tools.systemctl, args)
        if not done.exited_ok():
            raise UnitError.NO_MANAGER
        var text = done.stdout.copy()
        return _Props(
            property(text, "LoadState") == "loaded",
            property(text, "LoadState") == "masked",
            property(text, "ActiveState") == "active",
            property(text, "UnitFileState") == "disabled",
        )

    def _shown(self, unit: String) raises String -> _Props:
        """`_show`, with the reason a start or a reload says when the manager cannot be asked."""
        try:
            return self._show(unit)
        except:
            raise String("systemctl failed")

    def prepare(self, requested: String, passwords_off: Bool) raises Refused -> String:
        return requested.copy()

    def unit(self) raises UnitError -> SshdUnit:
        if self._show(String(SOCKET)).active:
            return SshdUnit.socket()
        var masked = False
        for name in ["ssh.service", "sshd.service"]:
            var props = self._show(String(name))
            if props.loaded:
                return SshdUnit.service(String(name))
            masked = masked or props.masked
        if masked:
            raise UnitError.MASKED
        raise UnitError.MISSING

    def start(self, unit: SshdUnit) raises String:
        if unit.kind != SshdUnit.SERVICE:
            return
        var props = self._shown(unit.name)
        if props.disabled:
            _ = self._succeed(self.tools.systemctl, ["enable", unit.name.copy()])
        if not props.active:
            _ = self._succeed(self.tools.systemctl, ["start", unit.name.copy()])

    def reload(self, unit: SshdUnit) raises String:
        if unit.kind == SshdUnit.LAUNCHD:
            return
        if unit.kind == SshdUnit.SOCKET:
            for name in self._socket_listeners():
                var props = self._shown(name)
                if props.active:
                    _ = self._succeed(self.tools.systemctl, ["reload", name.copy()])
            return
        _ = self._succeed(self.tools.systemctl, ["reload", unit.name.copy()])

    def check_config(self, candidate: String) raises String:
        self._privsep()
        _ = self._succeed(self.tools.sshd, ["-t", "-f", candidate.copy()])

    def effective(self, user: String) raises String -> Effective:
        var spec = "user=" + user + ",host=localhost,addr=127.0.0.1"
        self._privsep()
        var text = self._succeed(self.tools.sshd, ["-T", "-C", spec^])
        return Effective.parse(text)

    def groups(self, user: String) -> List[String]:
        var out = List[String]()
        try:
            var text = self._succeed(self.tools.id, ["-Gn", user.copy()])
            for word in text.split():
                out.append(String(word))
        except:
            return List[String]()
        return out^

    def banner(self, address: Listen) raises String:
        read_banner(address, BANNER_WAIT_MS)

    def accounts(self) -> List[SshAccount]:
        var passwd = String()
        try:
            passwd = read_text(join(self.tools.etc, "passwd"))
        except:
            passwd = String()
        var shadow = Optional[String]()
        try:
            shadow = Optional[String](read_text(join(self.tools.etc, "shadow")))
        except:
            shadow = Optional[String]()
        var out = List[SshAccount]()
        for line in lines(passwd):
            var fields = line.split(":")
            if len(fields) < 7 or fields[0].byte_length() == 0:
                continue
            var name = String(fields[0])
            var home = String(fields[5])
            var shell = String(fields[6])
            var keyed = False
            try:
                var keys = String(".ssh/authorized_keys")
                if home.byte_length() > 0:
                    keys = join(home, ".ssh/authorized_keys")
                var found = stat_follow(keys)
                keyed = Bool(found) and found.value().size > 0
            except:
                keyed = False
            var password = login_shell(shell) and usable_hash(shadow, name)
            if keyed or password:
                out.append(SshAccount(name^, keyed, password))
        return out^

    def host_key_fingerprints(self) -> List[String]:
        var dir = join(self.tools.etc, "ssh")
        var names = List[String]()
        try:
            names = list_names(dir)
        except:
            return List[String]()
        var out = List[String]()
        for name in names:
            if not (name.startswith("ssh_host_") and name.endswith("_key.pub")):
                continue
            try:
                var text = self._succeed(self.tools.ssh_keygen, ["-lf", join(dir, name)])
                var words = text.split()
                if len(words) > 1 and words[1].startswith("SHA256:"):
                    out.append(String(words[1]))
            except:
                continue
        return out^

    def revocations(self, ca_keys: List[String], serials: List[UInt64]) raises String -> List[UInt8]:
        if len(serials) == 0:
            return List[UInt8]()
        var made = List[UInt8]()
        var failed = Optional[String]()
        try:
            made = self._build_list(ca_keys, serials)
        except e:
            failed = Optional[String](e^)
        try:
            remove_tree(self.tools.work)
        except:
            pass
        if failed:
            raise failed.take()
        return made^

    def _build_list(self, ca_keys: List[String], serials: List[UInt64]) raises String -> List[UInt8]:
        """The binary list of `serials` revoked under each of `ca_keys`, built in the work directory."""
        var work = self.tools.work.copy()
        var spec = String()
        for serial in serials:
            spec += "serial: " + String(serial) + "\n"
        var spec_path = join(work, "spec")
        try:
            mkdir_p(work)
            write_plain(spec_path, spec.as_bytes())
            for at in range(len(ca_keys)):
                write_plain(join(work, "ca" + String(at) + ".pub"), (ca_keys[at] + "\n").as_bytes())
        except e:
            raise "the work directory: " + String(e)
        var list = join(work, "krl")
        for at in range(len(ca_keys)):
            var ca = join(work, "ca" + String(at) + ".pub")
            var args: List[String] = ["-k"]
            if at > 0:
                args.append("-u")
            args.append("-f")
            args.append(list.copy())
            args.append("-s")
            args.append(ca^)
            args.append(spec_path.copy())
            _ = self._succeed(self.tools.ssh_keygen, args)
        try:
            return read_file(list)
        except e:
            raise "the revocation list: " + String(e)


def property(text: String, key: String) -> String:
    """The value of `key` in what `systemctl show` printed; empty when it printed none."""
    for line in lines(text):
        var cut = line.find("=").or_else(-1)
        if cut < 0:
            continue
        if String(line[byte=:cut]) == key:
            return String(line[byte = cut + 1 :])
    return String()


def login_shell(shell: String) -> Bool:
    """Whether `shell` lets an account log in at all."""
    return not (shell.byte_length() == 0 or shell.endswith("nologin") or shell.endswith("/false"))


def usable_hash(shadow: Optional[String], name: String) -> Bool:
    """Whether `name` has a password hash a login can use; true when the shadow file cannot be read, so that an unknown is never
    taken for no password."""
    if not shadow:
        return True
    for line in lines(shadow.value()):
        var cut = line.find(":").or_else(-1)
        if cut < 0 or String(line[byte=:cut]) != name:
            continue
        var rest = String(line[byte = cut + 1 :])
        var end = rest.find(":").or_else(-1)
        var hash = String(rest[byte=:end]) if end >= 0 else rest.copy()
        if not (hash.byte_length() == 0 or hash.startswith("!") or hash.startswith("*")):
            return True
    return False
