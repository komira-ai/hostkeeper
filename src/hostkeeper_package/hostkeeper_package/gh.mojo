# =============================================================================
# gh.mojo -- the real `Verifier`: the pinned `gh attestation verify`, run offline.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/gh.rs, itself ported from kbf's `GhCheck`, with these differences from kbf:
#
#   * the signer is the daemon config's one `[trusted_signers]` entry, passed in each `Attest`; the package holds no
#     organisation, repository or workflow of its own;
#   * the attested source repository must belong to the organisation (`--owner`), and any repository of it may sign (design
#     Q12, option (a)): nothing compares the repository with the service;
#   * the signing workflow is the config's `workflow` path in any repository of the organisation. `gh` quotes
#     `--signer-workflow` as one exact workflow URL, which cannot say "any repository", so the check is
#     `--cert-identity-regex` on the certificate's signer URI, `^https://github\.com/<organisation>/[^/]+/<workflow>@refs/[^@]+$`,
#     with both config values escaped. The whole URI must match: after the workflow path comes `@` and a `refs/...` ref with no
#     further `@`, so a workflow whose file name merely starts with the configured one and an `@` is a different workflow and is
#     refused;
#   * `--deny-self-hosted-runners` is passed only when the config's `hosted_runner` is true;
#   * the config's refs are globs. The ref in the bundle's certificate is matched against them (`TrustedSigners.allows_ref`),
#     and a ref no glob matches is rejected without running `gh`; otherwise `gh` is run once, with that ref as `--source-ref`;
#   * the commit is the one the bundle's provenance names (`--source-digest`); `gh` checks it against the certificate, so a
#     bundle that lies about it is rejected.
#
# As in kbf, `gh` is started by absolute path with a fixed environment (no token, no prompts, a scratch home) and a proxy that
# refuses every connection, so the check is offline whatever the host's network does; the Sigstore trusted root is passed as
# `--custom-trusted-root`. The paths of `gh`, of the trusted root and of the scratch home come from the daemon, not from the
# config. `gh` and the trusted root are checked before each run (`FileTrust`): an untrusted one is no verdict on the package and
# makes the verifier `VerifyError.unavailable`.
#
# `gh` runs with the scratch home as its working directory, so every path it is given (the program, the archive, the bundle, the
# trusted root and the home) is made absolute first, against the daemon's own working directory; one that cannot be made
# absolute makes the verifier `VerifyError.unavailable`. The daemon installs `gh` and the trusted root under root-owned
# directories nobody else can write; `OwnedBy` checks the file and its directory.
#
# Deviations from the Rust: a trait object (`Box<dyn Runner>`, `Box<dyn FileTrust>`) is a type parameter
# (`GhVerifier[R, T]`); a path is text; `TrustError` (hostkeeper-config's `trust.rs`) is the struct of this module, one struct
# with a kind whose text is the Rust `Display`; `SystemRunner` keeps the child's output on pipes read as the child runs (komira's
# supervisor), where Rust keeps it in staging files, so it makes no file; the child leads its own process group, killed whole at
# the deadline; a child's environment of no variable at all is one variable, `SHLVL=0` (komira's supervisor inherits the
# environment of an empty list); `std::path::absolute` here makes a relative path absolute against the working directory and
# leaves the rest of the path as it is; `String::from_utf8_lossy` is the decoding of `complaint`.
#
# FFI-BOUNDARY: none of its own; komira's `supervisor` owns the child, its pipes and its process group, and `_sys` the files.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from std.pathlib import cwd
from supervisor import ChildSpec, Supervisor
from supervisor.proc_ffi import SIGKILL, proc_kill_group, proc_read_avail, proc_set_nonblocking

from hostkeeper_config.daemon import TrustedSigners
from hostkeeper_package._sys import IoError, fstat_fd, open_nofollow, stat_follow
from hostkeeper_package.ports import Attest, Attested, VerifyError, Verifier, remaining_secs
from hostkeeper_steps.clock import Stamp, StepClock

comptime ISSUER = "https://token.actions.githubusercontent.com"
"""The OIDC issuer of GitHub Actions, which signs the attestation's certificate."""
comptime PREDICATE = "https://slsa.dev/provenance/v1"
"""The kind of attestation `gh` is asked for: SLSA build provenance."""
comptime DEAD_PROXY = "http://127.0.0.1:9"
"""A proxy that refuses every connection (the discard port on loopback)."""
comptime _SIGNER_URI_START = "^https://github\\.com/"
"""The URL every signer URI of a GitHub Actions certificate starts with, as a regular expression."""
comptime _SIGNER_URI_END = "@refs/[^@]+$"
"""What ends a signer URI, as a regular expression: `@`, a `refs/...` ref with no further `@`, and the end of the text."""
comptime _REGEX_META = "\\.+*?()|[]{}^$"
"""The characters that mean something in a Go regular expression (`regexp.QuoteMeta`'s set)."""
comptime STDERR_BYTES: Int = 64 * 1024
"""The most bytes of `gh`'s standard error (and of its standard output) that are kept."""
comptime COMPLAINT_CHARS: Int = 160
"""The most characters of a complaint."""
comptime _READ_CHUNK: Int = 64 * 1024
comptime _READS_PER_POLL: Int = 16
"""The most reads of one pipe between two looks at the clock: a child that floods its output cannot keep the poll from the
deadline."""
comptime _LAST_READS: Int = 64
"""The most reads after the child ended: a pipe buffer's worth, many times."""


def quote_meta(text: String) -> String:
    """`text` with every character a Go regular expression gives a meaning escaped, as `regexp.QuoteMeta` does."""
    var meta_text = String(_REGEX_META)
    var meta = meta_text.as_bytes()
    var out = List[UInt8]()
    for b in text.as_bytes():
        for i in range(len(meta)):
            if meta[i] == b:
                out.append(UInt8(ord("\\")))
                break
        out.append(b)
    return String(unsafe_from_utf8=Span(out))


def signer_identity(signers: TrustedSigners) -> String:
    """The regular expression the certificate's signer URI must match in full: the config's workflow, in any repository of the
    config's organisation, then `@` and a ref with no further `@`."""
    return (
        String(_SIGNER_URI_START)
        + quote_meta(signers.organisation)
        + "/[^/]+/"
        + quote_meta(signers.workflow)
        + String(_SIGNER_URI_END)
    )


@fieldwise_init
struct EnvVar(Copyable, Equatable, Movable, Writable):
    """One variable of a child's environment."""

    var name: String
    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, "=", self.value)


struct Spawn(Copyable, Movable):
    """One run of a program."""

    var program: String
    """An absolute path."""
    var args: List[String]
    """The arguments, after the program's name."""
    var env: List[EnvVar]
    """The whole environment; nothing is inherited."""
    var cwd: String
    """The working directory."""
    var deadline: Stamp
    """When the program is killed, on the injected clock."""

    def __init__(out self, program: String, var args: List[String], var env: List[EnvVar], cwd: String, var deadline: Stamp):
        self.program = program.copy()
        self.args = args^
        self.env = env^
        self.cwd = cwd.copy()
        self.deadline = deadline^


struct Ran(Copyable, Movable):
    """How a run ended."""

    var code: Optional[Int]
    """The exit code; none when a signal ended it."""
    var timed_out: Bool
    """It was killed at the deadline."""
    var stderr: List[UInt8]
    """The first `STDERR_BYTES` of its standard error."""
    var stdout: List[UInt8]
    """The first `STDERR_BYTES` of its standard output."""

    def __init__(out self, code: Optional[Int], timed_out: Bool, var stderr: List[UInt8], var stdout: List[UInt8]):
        self.code = code.copy()
        self.timed_out = timed_out
        self.stderr = stderr^
        self.stdout = stdout^

    @staticmethod
    def default() -> Self:
        """No code, not timed out, no output."""
        return Self(None, False, List[UInt8](), List[UInt8]())


trait Runner(Copyable, Deinitable, Movable):
    """Runs a program to its end or its deadline."""

    def run(self, spawn: Spawn) raises IoError -> Ran:
        """How the run ended; an error is a program that could not be started."""
        ...


struct _Capture(Movable):
    """One capture pipe of a child: the first `STDERR_BYTES` of what it wrote."""

    var fd: Int32
    var kept: List[UInt8]
    var done: Bool

    def __init__(out self, fd: Int32):
        self.fd = fd
        self.kept = List[UInt8]()
        self.done = False

    def pump(mut self, mut buffer: List[UInt8]) -> Bool:
        """Reads what is ready now, in at most `_READS_PER_POLL` reads, and drops what is past the cap. Whether a byte or the
        end of the pipe was read."""
        var progressed = False
        for _ in range(_READS_PER_POLL):
            if self.done:
                break
            var got = proc_read_avail(self.fd, buffer, _READ_CHUNK)
            if got.bytes > 0:
                var room = STDERR_BYTES - len(self.kept)
                if room > 0:
                    var take = got.bytes
                    if take > room:
                        take = room
                    self.kept.extend(Span(buffer)[0:take])
                progressed = True
            elif got.would_block:
                break
            else:
                self.done = True
                progressed = True
        return progressed


struct SystemRunner[C: StepClock](Runner, Copyable, Movable):
    """The `Runner` of a host: a child process with no input, its standard output and its standard error each kept (the first
    `STDERR_BYTES`), polled once a second on `clock` and killed at the deadline. A deadline that has passed before the start
    starts nothing, and one that passes while the child runs wins over the child's exit seen at the same poll."""

    var clock: Self.C

    def __init__(out self, var clock: Self.C):
        self.clock = clock^

    def run(self, spawn: Spawn) raises IoError -> Ran:
        if remaining_secs(spawn.deadline, self.clock) == 0:
            var expired = Ran.default()
            expired.timed_out = True
            return expired^
        var spec = ChildSpec(spawn.program)
        for i in range(len(spawn.args)):
            spec.with_arg(spawn.args[i])
        var entries = List[String]()
        for i in range(len(spawn.env)):
            entries.append(spawn.env[i].name + "=" + spawn.env[i].value)
        if len(entries) == 0:
            entries.append("SHLVL=0")
        spec.set_env(entries^)
        spec.set_cwd(spawn.cwd)
        spec.set_own_process_group()
        spec.set_default_signals()
        spec.set_stdin_pipe()
        var sup = Supervisor()
        var pid = sup.spawn(spec)
        if pid < Int32(0):
            raise IoError.os(Int(-pid))
        sup.close_stdin()
        var group = sup.process_group()
        var out = _Capture(sup.stdout_fd())
        var err = _Capture(sup.stderr_fd())
        _ = proc_set_nonblocking(out.fd)
        _ = proc_set_nonblocking(err.fd)
        var buffer = List[UInt8](length=_READ_CHUNK, fill=UInt8(0))
        var timed_out = False
        while True:
            if remaining_secs(spawn.deadline, self.clock) == 0:
                # What is left of the child is ended whole: the group, and the child itself in case it left it.
                _ = proc_kill_group(group, SIGKILL)
                _ = sup.signal(SIGKILL)
                timed_out = True
                break
            var progressed = out.pump(buffer)
            progressed = err.pump(buffer) or progressed
            if sup.try_wait().collected:
                break
            if not progressed:
                self.clock.sleep_secs(1)
        var info = sup.wait_exit()
        # What the child wrote before it ended is read, bounded: a writer that left the group cannot keep this going.
        for _ in range(_LAST_READS):
            var more = out.pump(buffer)
            more = err.pump(buffer) or more
            if not more:
                break
        sup.close()
        var ran = Ran.default()
        ran.timed_out = timed_out
        if not timed_out and info.signal == Int32(-1):
            ran.code = Optional[Int](Int(info.exit_code))
        ran.stderr = err.kept.copy()
        ran.stdout = out.kept.copy()
        return ran^


struct TrustError(Copyable, Movable, Writable):
    """Why a file is not trusted: the Rust `TrustError`."""

    comptime IO: Int = 0
    """The file could not be examined."""
    comptime NOT_REGULAR: Int = 1
    """It is not a regular file."""
    comptime NOT_DIRECTORY: Int = 2
    """It is not a directory."""
    comptime OWNER: Int = 3
    """It belongs to someone else."""
    comptime WRITABLE: Int = 4
    """Its group or others can write it."""
    var kind: Int
    """Which refusal this is."""
    var io: Optional[IoError]
    """For `IO`: why."""
    var found: UInt32
    """For `OWNER`: the uid that owns it."""
    var wanted: UInt32
    """For `OWNER`: the uid that was trusted."""
    var mode: UInt32
    """For `WRITABLE`: the permission bits."""

    def __init__(out self, kind: Int, var io: Optional[IoError], found: UInt32, wanted: UInt32, mode: UInt32):
        self.kind = kind
        self.io = io^
        self.found = found
        self.wanted = wanted
        self.mode = mode

    @staticmethod
    def from_io(error: IoError) -> Self:
        return Self(Self.IO, Optional[IoError](error.copy()), 0, 0, 0)

    @staticmethod
    def not_regular() -> Self:
        return Self(Self.NOT_REGULAR, None, 0, 0, 0)

    @staticmethod
    def not_directory() -> Self:
        return Self(Self.NOT_DIRECTORY, None, 0, 0, 0)

    @staticmethod
    def owner(found: UInt32, wanted: UInt32) -> Self:
        return Self(Self.OWNER, None, found, wanted, 0)

    @staticmethod
    def writable(mode: UInt32) -> Self:
        return Self(Self.WRITABLE, None, 0, 0, mode)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.io.value())
        elif self.kind == Self.NOT_REGULAR:
            writer.write("not a regular file")
        elif self.kind == Self.NOT_DIRECTORY:
            writer.write("not a directory")
        elif self.kind == Self.OWNER:
            writer.write("owned by uid ", self.found, ", not the trusted uid ", self.wanted)
        else:
            writer.write("mode ", _octal(self.mode), " lets the group or others write it")


def _octal(n: UInt32) -> String:
    """`n` in base 8."""
    if n == 0:
        return String("0")
    var digits = List[UInt8]()
    var rest = n
    while rest > 0:
        digits.append(UInt8(ord("0")) + UInt8(rest & 7))
        rest = rest >> 3
    var out = String()
    for i in range(len(digits)):
        out += chr(Int(digits[len(digits) - 1 - i]))
    return out^


trait FileTrust(Copyable, Deinitable, Movable):
    """Whether a file may be believed without reading its content."""

    def check(self, path: String) raises TrustError:
        ...


def judge(found: UInt32, mode: UInt32, wanted: UInt32, also: List[UInt32]) raises TrustError:
    """Whether an owner and a mode are trusted: the owner is `wanted` or one of `also`, and neither the group nor others can
    write. The owner is judged first."""
    var known = found == wanted
    for i in range(len(also)):
        if also[i] == found:
            known = True
    if not known:
        raise TrustError.owner(found, wanted)
    if mode & 0o022 != 0:
        raise TrustError.writable(mode & 0o7777)


def absolute(path: String) raises IoError -> String:
    """`path` made absolute against the working directory without touching the file system. An empty path cannot be."""
    if path.byte_length() == 0:
        raise IoError.own(IoError.INVALID_INPUT, "cannot make an empty path absolute")
    if path.startswith("/"):
        return path.copy()
    try:
        return String(cwd()) + "/" + path
    except e:
        raise IoError.other(String(e))


@fieldwise_init
struct OwnedBy(FileTrust, Copyable, Equatable, Movable, Writable):
    """The `FileTrust` of a host: a regular file, not a link, owned by `uid` (root, 0, on a host) and writable by neither its
    group nor others, checked on the open file; and the directory that holds it, owned by `uid` or by root and writable by
    neither its group nor others, so that nobody else can swap the file for another between the check and its use. The
    directories above that one are not checked: the daemon installs the file under root-owned directories all the way up."""

    var uid: UInt32

    def check(self, path: String) raises TrustError:
        var meta: FileStat
        try:
            var fd = open_nofollow(path)
            meta = fstat_fd(fd)
        except e:
            raise TrustError.from_io(e)
        if meta.kind != FileKind.REGULAR:
            raise TrustError.not_regular()
        judge(meta.uid, UInt32(meta.mode), self.uid, List[UInt32]())
        var parent: FileStat
        try:
            var whole = absolute(path)
            # The parent of a path that opened as a file is a directory.
            var slash = whole.rfind("/").or_else(-1)
            var directory = whole.copy()
            if slash > 0:
                directory = String(whole[byte=0:slash])
            elif slash == 0:
                directory = String("/")
            parent = stat_follow(directory)
        except e:
            raise TrustError.from_io(e)
        var also = List[UInt32]()
        also.append(0)
        judge(parent.uid, UInt32(parent.mode), self.uid, also)

    def __eq__(self, other: Self) -> Bool:
        return self.uid == other.uid

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("OwnedBy { uid: ", self.uid, " }")


def _lossy_chars(bytes: Span[UInt8, _]) -> List[UInt8]:
    """The characters of `bytes` read as `String::from_utf8_lossy` reads them, each as itself when it is ASCII and as `0xFF`
    otherwise: a character beyond ASCII is one, and so is each maximal ill-formed piece."""
    var out = List[UInt8]()
    var i = 0
    var n = len(bytes)
    while i < n:
        var lead = Int(bytes[i])
        if lead < 0x80:
            out.append(UInt8(lead))
            i += 1
            continue
        var need = 0
        var low = 0x80
        var high = 0xBF
        if lead >= 0xC2 and lead <= 0xDF:
            need = 1
        elif lead == 0xE0:
            need = 2
            low = 0xA0
        elif lead >= 0xE1 and lead <= 0xEC:
            need = 2
        elif lead == 0xED:
            need = 2
            high = 0x9F
        elif lead >= 0xEE and lead <= 0xEF:
            need = 2
        elif lead == 0xF0:
            need = 3
            low = 0x90
        elif lead >= 0xF1 and lead <= 0xF3:
            need = 3
        elif lead == 0xF4:
            need = 3
            high = 0x8F
        out.append(UInt8(0xFF))
        if need == 0:
            i += 1
            continue
        if i + 1 >= n or Int(bytes[i + 1]) < low or Int(bytes[i + 1]) > high:
            i += 1
            continue
        var used = 2
        while used <= need and i + used < n and Int(bytes[i + used]) >= 0x80 and Int(bytes[i + used]) <= 0xBF:
            used += 1
        i += used
    return out^


def complaint(stderr: List[UInt8]) -> String:
    """The first line `gh` printed to its standard error, cut to `COMPLAINT_CHARS` characters, with anything but printable
    ASCII replaced by `?`: for the log, never for a decision."""
    var end = 0
    while end < len(stderr) and stderr[end] != UInt8(ord("\n")):
        end += 1
    # A line ends at `\n` or `\r\n`.
    if end < len(stderr) and end > 0 and stderr[end - 1] == UInt8(ord("\r")):
        end -= 1
    var chars = _lossy_chars(Span(stderr)[0:end])
    var out = List[UInt8]()
    for i in range(len(chars)):
        if i >= COMPLAINT_CHARS:
            break
        var c = chars[i]
        if (c >= UInt8(0x21) and c <= UInt8(0x7E)) or c == UInt8(0x20):
            out.append(c)
        else:
            out.append(UInt8(ord("?")))
    return String(unsafe_from_utf8=Span(out))


struct GhVerifier[R: Runner, T: FileTrust](Verifier, Copyable, Movable):
    """`gh attestation verify`, as the `Verifier` of a host."""

    var gh: String
    var trusted_root: String
    var home: String
    var runner: Self.R
    var trust: Self.T

    def __init__(
        out self, gh: String, trusted_root: String, home: String, var runner: Self.R, var trust: Self.T
    ):
        """`gh` is the pinned `gh`, `trusted_root` the Sigstore trusted root as `gh attestation trusted-root` prints it, and
        `home` a directory only root can write, which `gh` runs in."""
        self.gh = gh.copy()
        self.trusted_root = trusted_root.copy()
        self.home = home.copy()
        self.runner = runner^
        self.trust = trust^

    def args(self, request: Attest, trusted_root: String) -> List[String]:
        """The arguments of `gh` for `request`, the archive, the bundle and `trusted_root` as given.

        ```text
        attestation verify <archive> --bundle <bundle> --custom-trusted-root <root>
          --owner <organisation> --cert-identity-regex <signer_identity>
          --cert-oidc-issuer <ISSUER> --source-ref <ref> --source-digest <commit>
          --predicate-type <PREDICATE> [--deny-self-hosted-runners]
        ```
        """
        var args = List[String]()
        args.append("attestation")
        args.append("verify")
        args.append(request.archive)
        args.append("--bundle")
        args.append(request.bundle)
        args.append("--custom-trusted-root")
        args.append(trusted_root)
        var flags = List[String]()
        var values = List[String]()
        flags.append("--owner")
        values.append(request.signers.organisation)
        flags.append("--cert-identity-regex")
        values.append(signer_identity(request.signers))
        flags.append("--cert-oidc-issuer")
        values.append(ISSUER)
        flags.append("--source-ref")
        values.append(request.source_ref.as_str())
        flags.append("--source-digest")
        values.append(request.commit.as_str())
        flags.append("--predicate-type")
        values.append(PREDICATE)
        for i in range(len(flags)):
            args.append(flags[i])
            args.append(values[i])
        if request.signers.hosted_runner:
            args.append("--deny-self-hosted-runners")
        return args^

    def env(self, home: String) -> List[EnvVar]:
        """The whole environment `gh` gets: a fixed `PATH`, the scratch home and a configuration directory in it, no prompts,
        update notices or colour, and a proxy that refuses every connection. Nothing of the daemon's environment, a token
        included, is in it."""
        var env = List[EnvVar]()
        env.append(EnvVar("PATH", "/usr/bin:/bin"))
        env.append(EnvVar("HOME", home))
        env.append(EnvVar("GH_CONFIG_DIR", home + "/config"))
        env.append(EnvVar("GH_NO_UPDATE_NOTIFIER", "1"))
        env.append(EnvVar("GH_PROMPT_DISABLED", "1"))
        env.append(EnvVar("NO_COLOR", "1"))
        env.append(EnvVar("HTTPS_PROXY", DEAD_PROXY))
        env.append(EnvVar("HTTP_PROXY", DEAD_PROXY))
        env.append(EnvVar("ALL_PROXY", DEAD_PROXY))
        return env^

    def verify(self, request: Attest) raises VerifyError -> Attested:
        """Rejects a ref none of the signer's globs matches, without running `gh`; then makes the paths absolute, checks `gh`
        and the trusted root, runs `gh` once and reads its verdict: exit 0 is attested, another exit code is
        `VerifyError.rejected` with `gh`'s first line of complaint, a `gh` killed at the deadline is `VerifyError.timed_out`,
        and a `gh` that cannot start, is ended by a signal, is not trusted or is given a path that cannot be made absolute is
        `VerifyError.unavailable`."""
        var source_ref = request.source_ref.as_str()
        if not request.signers.allows_ref(source_ref):
            raise VerifyError.rejected("the ref " + source_ref + " matches none of the trusted signer's refs")
        var gh: String
        var root: String
        var home: String
        var asked = request.copy()
        try:
            gh = absolute(self.gh)
            root = absolute(self.trusted_root)
            home = absolute(self.home)
            asked.archive = absolute(request.archive)
            asked.bundle = absolute(request.bundle)
        except:
            raise VerifyError.unavailable()
        try:
            self.trust.check(gh)
            self.trust.check(root)
        except:
            raise VerifyError.unavailable()
        var spawn = Spawn(gh, self.args(asked, root), self.env(home), home, request.deadline.copy())
        var ran: Ran
        try:
            ran = self.runner.run(spawn)
        except:
            raise VerifyError.unavailable()
        if ran.timed_out:
            raise VerifyError.timed_out()
        if not ran.code:
            raise VerifyError.unavailable()
        if ran.code.value() == 0:
            return Attested(request.commit.copy(), request.source_ref.copy())
        raise VerifyError.rejected(complaint(ran.stderr))
