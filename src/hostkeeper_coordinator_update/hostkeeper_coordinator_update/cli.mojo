# =============================================================================
# cli.mojo -- the command line, and the program run from it.
# =============================================================================
#
# Port of `Flags` and its validators (`container_name`, `https_url`,
# `linux_platform`, `parse_version`) of crates/xtask/src/coordinator_update.rs,
# of `UpdateCli`, `run_update` and `coordinator_update_main` of
# crates/xtask/src/lib.rs, of `Flags` of crates/xtask/src/db_backup.rs and of
# the `DbBackup` verb of lib.rs, over komira's `cli_flags` instead of clap. The
# program runs the update, which is the default (no verb word), and the second
# verb `db-backup` (design open question 11). The update's flags are on the root,
# so a required one cannot be `.required()` there (the `db-backup` verb would
# need it too): they are checked after the parse, with clap's text. `db-backup`
# takes `-- <command>...`, which `cli_flags` has no positionals for: the
# command is split off by hand before the flags are read.
# =============================================================================

from std.sys import stderr, stdout

from cli_flags import CliError, CliErrorKind, Command, EXIT_USAGE, Flag, Parsed
from cli_flags.error import output_fd

from hostkeeper_config import Platform, debug_str

from hostkeeper_coordinator_update.contract import BadValue, Version, linux_platform
from hostkeeper_coordinator_update.db_backup import run as run_db_backup
from hostkeeper_coordinator_update.files import join
from hostkeeper_coordinator_update.offline import OfflineGh, OwnedByRootOr
from hostkeeper_coordinator_update.public import API, CA_BUNDLE, PublicReleases, SITE, roots
from hostkeeper_coordinator_update.system import SystemExec, effective_uid, host_pause
from hostkeeper_coordinator_update.update import (
    DEFAULT_CONTAINER,
    DOCKER_SOCKET,
    GH,
    GH_HOME,
    TRUSTED_ROOT,
    Flags,
)
from hostkeeper_coordinator_update.update import run as run_update
from hostkeeper_coordinator_update.web import HttpsWeb, https_web

comptime VERSION = "0.1.0"
"""The version `--version` reports: the workspace's version when this was
written, a literal like hello's; a release sets it."""

comptime PROGRAM = "hostkeeper-coordinator-update"
"""The program's name: the start of `--version`, of usage lines and of the
error line."""

comptime DB_BACKUP = "db-backup"
"""The word of the second verb."""

comptime U32_MAX: UInt64 = 4294967295
"""The largest `--ready-checks` and `--keep`."""

comptime _NOT_IN_RANGE = " is not in 1..=4294967295"


@fieldwise_init
struct CallKind(Equatable, ImplicitlyCopyable):
    """What the command line asks for."""

    var _value: Int

    comptime UPDATE = CallKind(0)
    """One update of the coordinator (no verb word)."""
    comptime DB_BACKUP = CallKind(1)
    """One backup of the coordinator's database (`db-backup`)."""

    def __eq__(self, other: Self) -> Bool:
        return self._value == other._value


struct Call(Movable):
    """A parsed command line."""

    var kind: CallKind
    """`UPDATE` or `DB_BACKUP`."""
    var flags: Flags
    """The update's flags (`UPDATE`); placeholders for `DB_BACKUP`."""
    var into: String
    """The directory of the dumps (`DB_BACKUP`)."""
    var keep: UInt32
    """How many dumps to keep, at least 1 (`DB_BACKUP`)."""
    var command: List[String]
    """The dump command and its arguments, after `--` (`DB_BACKUP`)."""

    def __init__(out self, kind: CallKind, var flags: Flags, var into: String, keep: UInt32, var command: List[String]):
        self.kind = kind
        self.flags = flags^
        self.into = into^
        self.keep = keep
        self.command = command^


# ---------------------------------------------------------------------------
# The validators, word for word those of coordinator_update.rs. Each answers
# the reason a text is refused, none when it is taken.
# ---------------------------------------------------------------------------


def _is_alnum(b: UInt8) -> Bool:
    return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122)


def container_name_refusal(text: String) -> Optional[String]:
    """Why `text` is not a container name as docker takes it (letters,
    digits, `_`, `.` and `-`, at most 64, not starting with one of the last
    three), none when it is."""
    var bytes = text.as_bytes()
    var ok = len(bytes) > 0 and len(bytes) <= 64 and _is_alnum(bytes[0])
    for i in range(len(bytes)):
        var b = bytes[i]
        ok = ok and (_is_alnum(b) or b == 95 or b == 46 or b == 45)
    if ok:
        return Optional[String]()
    return Optional[String](
        "not a container name: "
        + debug_str(text)
        + " (letters, digits, _ . -, at most 64, starting with a letter or digit)"
    )


def _is_host_char(b: UInt8) -> Bool:
    return _is_alnum(b) or b == 46 or b == 45 or b == 58 or b == 91 or b == 93


def _port_ok(port: String) -> Bool:
    """Whether `port` is a number of 1 to 65535, as Rust's `u16` parse reads
    it (decimal digits, leading zeros allowed) and greater than 0."""
    var bytes = port.as_bytes()
    if len(bytes) == 0:
        return False
    var value = 0
    for i in range(len(bytes)):
        if bytes[i] < 48 or bytes[i] > 57:
            return False
        value = value * 10 + Int(bytes[i] - 48)
        if value > 65535:
            return False
    return value > 0


def https_url_refusal(text: String) -> Optional[String]:
    """Why `text` is not `https://<host>[:<port>]` and nothing more, none when
    it is."""
    var prefix = "https://"
    var lead = "not an https://<host>[:<port>] URL: " + debug_str(text) + " ("
    if not text.startswith(prefix):
        return Optional[String](lead + "it must start with https://)")
    var rest = String(text[byte = prefix.byte_length() :])
    var bytes = rest.as_bytes()
    var chars_ok = len(bytes) > 0
    for i in range(len(bytes)):
        chars_ok = chars_ok and _is_host_char(bytes[i])
    if not chars_ok:
        return Optional[String](lead + "only a host and a port, no path, user or query)")
    # `rsplit_once(':')`, used only when the host does not end in ':' and the
    # port holds no ']' (a bracketed IPv6 address without a port).
    var host = rest.copy()
    var port = Optional[String]()
    var cut = -1
    for i in range(len(bytes)):
        if bytes[i] == 58:
            cut = i
    if cut >= 0:
        var before = String(rest[byte=:cut])
        var after = String(rest[byte = cut + 1 :])
        if not before.endswith(":") and after.find("]").or_else(-1) < 0:
            host = before^
            port = Optional[String](after^)
    var port_ok = not port or _port_ok(port.value())
    if host.byte_length() == 0 or not port_ok:
        return Optional[String](lead + "the host is empty or the port is not 1 to 65535)")
    return Optional[String]()


def platform_refusal(text: String) -> Optional[String]:
    """Why `text` names no Linux platform of the coordinator's image, none when
    it does."""
    if linux_platform(text):
        return Optional[String]()
    return Optional[String](
        "not a platform of the coordinator's image: " + debug_str(text) + " (linux-x86_64 or linux-arm64)"
    )


def default_platform() -> Platform:
    """The platform of this build: the Linux platform of its CPU family
    (`DEFAULT_PLATFORM` of the Rust: arm64 for aarch64, else x86_64)."""
    var current = Platform.current()
    if current == Platform.LINUX_ARM64 or current == Platform.MACOS_ARM64:
        return Platform.LINUX_ARM64
    return Platform.LINUX_X86_64


# ---------------------------------------------------------------------------
# The command.
# ---------------------------------------------------------------------------


def _about() -> String:
    return (
        String("Roll the coordinator's container forward to the newest published release, on the machine that runs it: ")
        + "download the release's image tarball from GitHub's public URLs (no token), check its sum and its "
        + "attestation offline with the pinned gh, load it, check what docker loaded, create the new container with "
        + "the old one's command line, mounts and volumes, and replace the old one once the new one is ready; when "
        + "it is not, the old one is started again and the version is marked failed. Changes nothing when the "
        + "running version is at least the target, or when GitHub's limit of requests without a token is used up. "
        + "The verb db-backup takes one backup of the coordinator's database instead."
    )


def program() -> Command:
    """The command line: the update's flags on the root, with the defaults
    and the help of the Rust doc comments, and the verb `db-backup` with
    `--into` and `--keep`. `--download-dir`, `--coordinator-url` and
    `--ca-file` are required of the update, checked by `parse`."""
    return (
        Command(String(PROGRAM), _about())
        .with_version(String(VERSION))
        .flag(
            Flag.string("container", "The coordinator's container.").default(String(DEFAULT_CONTAINER))
        )
        .flag(
            Flag.string(
                "download-dir",
                (
                    "Where release files are kept, in `v<version>/`; it must exist. A version that did not become"
                    " ready leaves `failed-v<version>` here, whose text says why. Required."
                ),
            )
        )
        .flag(Flag.string("docker-socket", "Docker's unix socket.").default(String(DOCKER_SOCKET)))
        .flag(
            Flag.string(
                "coordinator-url",
                (
                    "The coordinator's private listener, `https://<host>[:<port>]`, whose `/v1/version` says which"
                    " version runs. Required."
                ),
            )
        )
        .flag(Flag.string("ca-file", "The CA its certificate chains to. Required."))
        .flag(
            Flag.string(
                "platform",
                "The image to load: `linux-x86_64` or `linux-arm64` (default: this build's).",
            ).default(default_platform().as_str())
        )
        .flag(
            Flag.string(
                "target-version",
                (
                    "The version to run, `X.Y.Z` (default: the newest published release). Not `--version`, which"
                    " prints the program's own stamp."
                ),
            )
        )
        .flag(
            Flag.unsigned("ready-checks", "How many times to check that the new container is ready, at most.")
            .default(String("60"))
        )
        .flag(Flag.unsigned("check-every-secs", "The seconds between two readiness checks.").default(String("5")))
        .flag(
            Flag.unsigned(
                "stop-timeout-secs", "The seconds the old container gets to stop before it is killed."
            ).default(String("30"))
        )
        .flag(
            Flag.string("curl", "The `curl` program, which reaches docker and the coordinator.").default(String("curl"))
        )
        .flag(
            Flag.string(
                "gh",
                "The pinned `gh`, which checks each attestation offline: owned by root, writable by no one else.",
            ).default(String(GH))
        )
        .flag(
            Flag.string(
                "trusted-root",
                (
                    "The Sigstore trusted root `gh` checks with (`gh attestation trusted-root`): owned by root,"
                    " writable by no one else."
                ),
            ).default(String(TRUSTED_ROOT))
        )
        .flag(
            Flag.string(
                "ca-bundle", "The PEM file of the roots that GitHub's certificates must chain to."
            ).default(String(CA_BUNDLE))
        )
        .flag(Flag.string("github-api-url", "GitHub's API, which lists the releases.").default(String(API)))
        .flag(Flag.string("github-url", "GitHub's site, which serves the release assets.").default(String(SITE)))
        .subcommand(
            Command(
                String(DB_BACKUP),
                (
                    "One backup of the coordinator's database: run the dump command after `--` with its output into a"
                    " new numbered file of `--into` (mode 0600), and keep the newest `--keep` dumps. A dump that"
                    " fails or writes nothing is not kept, and removes no older one."
                ),
            )
            .flag(
                Flag.string(
                    "into", "The directory of the dumps: a directory closed to group and others."
                ).required()
            )
            .flag(
                Flag.unsigned(
                    "keep", "How many dumps to keep, the new one among them (at least 1)."
                ).required()
            )
        )
    )


# ---------------------------------------------------------------------------
# Reading the parsed flags.
# ---------------------------------------------------------------------------


def _refuse(parsed: Parsed, name: String, why: String) raises CliError:
    """Raises the refusal of the value of `--name`, in clap's text."""
    var refused = parsed.value_error(name, why)
    raise refused^


def _text_or_empty(parsed: Parsed, name: String) raises CliError -> String:
    if parsed.has(name):
        return parsed.string(name)
    return String()


def _count(parsed: Parsed, name: String) raises CliError -> UInt32:
    """A flag of clap's `u32` with `range(1..)`: 1 to 4294967295."""
    var n = parsed.unsigned(name)
    if n < 1 or n > U32_MAX:
        _refuse(parsed, name, String(n) + _NOT_IN_RANGE)
    return UInt32(n)


def _missing_required(names: List[String]) -> CliError:
    """clap's refusal of an update run that lacks required flags."""
    var listed = String()
    var usage = String(PROGRAM) + " [OPTIONS]"
    var all = List[String]()
    all.append("download-dir")
    all.append("coordinator-url")
    all.append("ca-file")
    for i in range(len(names)):
        listed += "  --" + names[i] + " <" + names[i].upper().replace("-", "_") + ">\n"
    for i in range(len(all)):
        usage += " --" + all[i] + " <" + all[i].upper().replace("-", "_") + ">"
    return CliError(
        CliErrorKind.MISSING_REQUIRED,
        "--" + names[0],
        String(
            "error: the following required arguments were not provided:\n",
            listed,
            "\nUsage: ",
            usage,
            "\n\nFor more information, try '--help'.\n",
        ),
        EXIT_USAGE,
    )


def _update_flags(parsed: Parsed) raises CliError -> Flags:
    """The update's flags: every value validated as the Rust's value parsers
    do, in declaration order, then the required flags checked."""
    var container = parsed.string("container")
    var why = container_name_refusal(container)
    if why:
        _refuse(parsed, "container", why.value())
    var coordinator_url = _text_or_empty(parsed, "coordinator-url")
    if parsed.has("coordinator-url"):
        why = https_url_refusal(coordinator_url)
        if why:
            _refuse(parsed, "coordinator-url", why.value())
    var platform_text = parsed.string("platform")
    why = platform_refusal(platform_text)
    if why:
        _refuse(parsed, "platform", why.value())
    var target = Optional[Version]()
    if parsed.has("target-version"):
        var version_text = parsed.string("target-version")
        var bad = Optional[BadValue]()
        try:
            target = Optional[Version](Version.parse(version_text))
        except e:
            bad = Optional[BadValue](e)
        if bad:
            _refuse(parsed, "target-version", String(bad.value()))
    var ready_checks = _count(parsed, "ready-checks")
    var api = parsed.string("github-api-url")
    why = https_url_refusal(api)
    if why:
        _refuse(parsed, "github-api-url", why.value())
    var site = parsed.string("github-url")
    why = https_url_refusal(site)
    if why:
        _refuse(parsed, "github-url", why.value())
    var missing = List[String]()
    if not parsed.given("download-dir"):
        missing.append("download-dir")
    if not parsed.given("coordinator-url"):
        missing.append("coordinator-url")
    if not parsed.given("ca-file"):
        missing.append("ca-file")
    if len(missing) > 0:
        raise _missing_required(missing)
    var platform = linux_platform(platform_text)
    return Flags(
        container.copy(),
        parsed.string("download-dir"),
        parsed.string("docker-socket"),
        coordinator_url.copy(),
        parsed.string("ca-file"),
        platform.value(),
        target.copy(),
        ready_checks,
        parsed.unsigned("check-every-secs"),
        parsed.unsigned("stop-timeout-secs"),
        parsed.string("curl"),
        parsed.string("gh"),
        parsed.string("trusted-root"),
        parsed.string("ca-bundle"),
        api.copy(),
        site.copy(),
    )


def _blank_flags() -> Flags:
    """The flags of a `db-backup` call, which does not read them."""
    return Flags(
        String(),
        String(),
        String(),
        String(),
        String(),
        default_platform(),
        Optional[Version](),
        UInt32(1),
        UInt64(0),
        UInt64(0),
        String(),
        String(),
        String(),
        String(),
        String(),
        String(),
    )


# ---------------------------------------------------------------------------
# Splitting off the dump command.
# ---------------------------------------------------------------------------


struct _Split(Movable):
    """The arguments `cli_flags` reads, and the dump command after `--`."""

    var shown: List[String]
    var command: List[String]

    def __init__(out self, var shown: List[String], var command: List[String]):
        self.shown = shown^
        self.command = command^


def _takes_no_value(arg: String) -> Bool:
    return arg == "--help" or arg == "-h" or arg == "--version" or arg == "-V"


def _verb_index(args: List[String]) -> Int:
    """The index of the `db-backup` word, which is the first bare word that is
    not a flag's value; -1 when there is none. Every flag of the root takes a
    value, as `--name value` or `--name=value`."""
    var i = 0
    while i < len(args):
        var arg = args[i].copy()
        if arg == "--":
            return -1
        if arg.startswith("-"):
            if arg.find("=").or_else(-1) < 0 and not _takes_no_value(arg):
                i += 1
        else:
            if arg == DB_BACKUP:
                return i
            return -1
        i += 1
    return -1


def _split(args: List[String]) -> _Split:
    """Everything after the first `--` that follows `db-backup` is the dump
    command; the rest is what `cli_flags` reads."""
    var verb = _verb_index(args)
    var shown = List[String]()
    var command = List[String]()
    var cut = len(args)
    if verb >= 0:
        for j in range(verb + 1, len(args)):
            if args[j] == "--":
                cut = j
                break
    for i in range(cut):
        shown.append(args[i].copy())
    for j in range(cut + 1, len(args)):
        command.append(args[j].copy())
    return _Split(shown^, command^)


def _no_command() -> CliError:
    """clap's refusal of `db-backup` with no command after `--`."""
    return CliError(
        CliErrorKind.MISSING_REQUIRED,
        String("<COMMAND>..."),
        String(
            "error: the following required arguments were not provided:\n  <COMMAND>...\n\nUsage: ",
            PROGRAM,
            " db-backup --into <INTO> --keep <KEEP> -- <COMMAND>...\n\nFor more information, try '--help'.\n",
        ),
        EXIT_USAGE,
    )


def parse(args: List[String]) raises CliError -> Call:
    """Reads the arguments after the program name. `--help`, `--version` and a
    refused command line raise the `CliError` to print (its `text`, on the fd
    `output_fd` gives) and exit with (its `exit_status`)."""
    var split = _split(args)
    var parsed = program().parse(split.shown)
    if parsed.subcommand_name() == DB_BACKUP:
        ref sub = parsed.subcommand()
        var into = sub.string("into")
        var keep = _count(sub, "keep")
        if len(split.command) == 0:
            raise _no_command()
        return Call(CallKind.DB_BACKUP, _blank_flags(), into^, keep, split.command.copy())
    var flags = _update_flags(parsed)
    return Call(CallKind.UPDATE, flags^, String(), UInt32(0), List[String]())


# ---------------------------------------------------------------------------
# Running.
# ---------------------------------------------------------------------------


struct _Outcome(Movable):
    """What a verb did: its report lines, or the text of its failure."""

    var lines: List[String]
    var failure: Optional[String]

    def __init__(out self, var lines: List[String], var failure: Optional[String]):
        self.lines = lines^
        self.failure = failure^

    @staticmethod
    def failed(why: String) -> _Outcome:
        return _Outcome(List[String](), Optional[String](why.copy()))


def _update_outcome(flags: Flags) -> _Outcome:
    """One run of the update with its flags, against GitHub's public URLs, the
    pinned `gh` offline, `curl` and docker (`run_update` of lib.rs)."""
    var pem = String()
    try:
        pem = roots(flags.ca_bundle)
    except e:
        return _Outcome.failed(String(e))
    var web = Optional[HttpsWeb]()
    try:
        web = Optional[HttpsWeb](https_web(pem))
    except e:
        return _Outcome.failed(String(e))
    var releases = PublicReleases(
        web.take(), flags.github_api_url.copy(), flags.github_url.copy(), flags.download_dir.copy()
    )
    var trust = OwnedByRootOr(effective_uid())
    var verifier = OfflineGh(
        flags.gh.copy(), flags.trusted_root.copy(), join(flags.download_dir, String(GH_HOME)), SystemExec(), trust^
    )
    var pause = host_pause()
    try:
        var lines = run_update(flags, releases, verifier, SystemExec(), pause)
        return _Outcome(lines^, Optional[String]())
    except e:
        return _Outcome.failed(String(e))


def _db_backup_outcome(call: Call) -> _Outcome:
    try:
        var lines = run_db_backup(call.into, call.keep, call.command)
        return _Outcome(lines^, Optional[String]())
    except e:
        return _Outcome.failed(String(e))


def _report_cli(error: CliError) -> Int:
    """Prints a refused command line (or the help, or the version) where
    `cli_flags` puts it and answers its exit status."""
    if output_fd(error) == 1:
        print(error.text, end="", file=stdout)
    else:
        print(error.text, end="", file=stderr)
    return error.exit_status


def _execute(call: Call) -> Int:
    var outcome = _Outcome(List[String](), Optional[String]())
    if call.kind == CallKind.DB_BACKUP:
        outcome = _db_backup_outcome(call)
    else:
        outcome = _update_outcome(call.flags)
    if outcome.failure:
        print(String(PROGRAM) + ": " + outcome.failure.value(), file=stderr)
        return 1
    for i in range(len(outcome.lines)):
        print(outcome.lines[i])
    return 0


def main_with(args: List[String]) -> Int:
    """Runs the program with the arguments after the program name and answers
    the exit status: 0 with the report lines on stdout; 1 with
    `hostkeeper-coordinator-update: <reason>` on stderr; 2 for a refused
    command line (its text on stderr); 0 for `--help` and `--version`."""
    try:
        var call = parse(args)
        return _execute(call)
    except e:
        return _report_cli(e)
