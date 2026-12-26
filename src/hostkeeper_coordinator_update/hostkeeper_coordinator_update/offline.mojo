# =============================================================================
# offline.mojo -- the updater's verifier: the pinned `gh attestation verify`,
# run offline.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/offline.rs, whose module
# text holds for this one:
#
# - `gh` is the pinned one (`--gh`), started by absolute path with a fixed
#   environment: no token, no prompts, a scratch home in the download
#   directory, and a proxy that refuses every connection (`DEAD_PROXY`), so
#   the check is offline whatever the machine's network does;
# - the Sigstore trusted root is the file `--trusted-root`, passed as
#   `--custom-trusted-root`;
# - `gh` and the trusted root are checked before each run (`FileTrust`): a
#   regular file, not a link, owned by root or by the user the updater runs
#   as, writable by neither its group nor others, in a directory that is the
#   same; an untrusted one fails the check;
# - the attestation comes from the release's bundle, never fetched.
#
# What `gh` printed is read back for the caller to check again (judge.mojo).
# A Mojo `String` is always text, so Rust's "the path is not UTF-8" refusals
# have no counterpart here.
# =============================================================================

from json import JsonValue, parse_json_bytes

from hostkeeper_coordinator_update.files import IoError, absolute, link_meta, make_dirs, meta
from hostkeeper_coordinator_update.contract import Commit, Signer
from hostkeeper_coordinator_update.github import attestations_of, verify_args
from hostkeeper_coordinator_update.ports import (
    Attestation,
    ExecSealed,
    FileTrust,
    PortError,
    Ran,
    Sealed,
    Verifier,
)

comptime ISSUER = "https://token.actions.githubusercontent.com"
"""The OIDC issuer of GitHub Actions, which signs the attestation's
certificate."""

comptime PREDICATE = "https://slsa.dev/provenance/v1"
"""The kind of attestation `gh` is asked for: SLSA build provenance."""

comptime DEAD_PROXY = "http://127.0.0.1:9"
"""A proxy that refuses every connection (the discard port on loopback)."""

comptime COMPLAINT_CHARS: Int = 300
"""The most characters of `gh`'s complaint that are kept."""

comptime WHAT = "gh attestation verify (offline)"
"""What the errors of the check name."""


def _octal(value: Int) -> String:
    """`value` in base 8 with no leading zero, as Rust's `{:o}`."""
    if value <= 0:
        return String("0")
    var digits = List[UInt8]()
    var rest = value
    while rest > 0:
        digits.append(UInt8(48 + rest % 8))
        rest = rest // 8
    var out = String()
    var i = len(digits) - 1
    while i >= 0:
        out += chr(Int(digits[i]))
        i -= 1
    return out^


struct OwnedByRootOr(Copyable, FileTrust, Movable):
    """The `FileTrust` of a host: the file and its directory are owned by
    root or by `uid` (the user the updater runs as) and writable by neither
    the group nor others; the file is regular and not a link."""

    var uid: Int
    """The user the updater runs as."""

    def __init__(out self, uid: Int):
        self.uid = uid

    def judge(self, path: String, owner: Int, mode: Int) -> Optional[String]:
        """Why `path`, owned by `owner` with `mode`, may not be believed;
        none when it may."""
        if owner != 0 and owner != self.uid:
            return Optional[String](
                path + " is owned by uid " + String(owner) + ", not by root or uid " + String(self.uid)
            )
        if (mode & 0o022) != 0:
            return Optional[String](
                path + " is writable by its group or others (mode " + _octal(mode & 0o7777) + ")"
            )
        return Optional[String]()

    def _why(self, path: String) raises IoError -> Optional[String]:
        """`check`, with a failed `lstat` or `stat` raised."""
        var m = link_meta(path)
        if not m.is_file():
            return Optional[String](path + " is not a regular file")
        var why = self.judge(path, m.uid, m.mode)
        if why:
            return why
        # The caller passes an absolute path, so a file has a parent; a path
        # with no `/` has the empty one, as Rust's `Path::parent` says.
        var cut = path.rfind("/")
        var dir = String("")
        if cut == 0:
            dir = String("/")
        elif cut > 0:
            dir = String(path[byte=:cut])
        var d = meta(dir)
        return self.judge(dir, d.uid, d.mode)

    def check(mut self, path: String) -> Optional[String]:
        """Why `path` is not trusted: it is not a regular file, or it or its
        directory fails `judge`; none when it is trusted. A failed `lstat`
        or `stat` is `<path>: <why>` (the why is Mojo's text)."""
        try:
            return self._why(path)
        except e:
            return Optional[String](String(e))


def env(home: String) -> List[String]:
    """The whole environment `gh` gets, the daemon's, `NAME=value` each: a
    fixed `PATH`, the scratch home and a configuration directory in it, no
    prompts, update notices or colour, and a proxy that refuses every
    connection. Nothing of the updater's environment, a token included, is in
    it."""
    var out = List[String]()
    out.append(String("PATH=/usr/bin:/bin"))
    out.append("HOME=" + home)
    out.append("GH_CONFIG_DIR=" + home + "/config")
    out.append(String("GH_NO_UPDATE_NOTIFIER=1"))
    out.append(String("GH_PROMPT_DISABLED=1"))
    out.append(String("NO_COLOR=1"))
    out.append(String("HTTPS_PROXY=") + DEAD_PROXY)
    out.append(String("HTTP_PROXY=") + DEAD_PROXY)
    out.append(String("ALL_PROXY=") + DEAD_PROXY)
    return out^


def _is_space(c: Int) -> Bool:
    """Whether `c` is white space as Rust's `char::is_whitespace` says."""
    return (
        (c >= 9 and c <= 13)
        or c == 32
        or c == 0x85
        or c == 0xA0
        or c == 0x1680
        or (c >= 0x2000 and c <= 0x200A)
        or c == 0x2028
        or c == 0x2029
        or c == 0x202F
        or c == 0x205F
        or c == 0x3000
    )


def complaint(stderr: List[UInt8]) -> String:
    """What `gh` printed on its standard error: its lines that are not
    blank, trimmed and joined by `; `, cut to `COMPLAINT_CHARS` characters,
    with anything but printable ASCII made `?`. For the report, never for a
    decision."""
    var text = String(from_utf8_lossy=Span(stderr))
    var points = List[Int]()
    for c in text.codepoints():
        points.append(Int(c.to_u32()))
    var joined = List[Int]()
    var lines = 0
    var start = 0
    for i in range(len(points) + 1):
        if i == len(points) or points[i] == 10:
            var a = start
            var b = i
            while a < b and _is_space(points[a]):
                a += 1
            while b > a and _is_space(points[b - 1]):
                b -= 1
            if b > a:
                if lines > 0:
                    joined.append(59)
                    joined.append(32)
                for j in range(a, b):
                    joined.append(points[j])
                lines += 1
            start = i + 1
    if lines == 0:
        return String("it failed and said nothing")
    var out = String()
    var n = len(joined)
    if n > COMPLAINT_CHARS:
        n = COMPLAINT_CHARS
    for k in range(n):
        var c = joined[k]
        if c >= 32 and c <= 126:
            out += chr(c)
        else:
            out += "?"
    return out^


def _absolute(path: String) raises PortError -> String:
    """`path` made absolute against the working directory, without touching
    the filesystem."""
    try:
        return absolute(path)
    except e:
        raise PortError(String(WHAT), String(e))


def _start[X: ExecSealed](mut exec: X, run: Sealed, gh: String) raises PortError -> Ran:
    """How the run of `gh` ended; an error when it could not be started."""
    try:
        return exec.spawn_sealed(run)
    except e:
        raise PortError(String(WHAT), gh + " could not be started: " + String(e))


def _parse(bytes: List[UInt8]) raises PortError -> JsonValue:
    """What `gh` printed as JSON. Rust says `not JSON: <serde_json's text>`;
    the text after the prefix is komira json's."""
    try:
        return parse_json_bytes(bytes)
    except e:
        raise PortError(String(WHAT), "not JSON: " + String(e))


struct OfflineGh[X: ExecSealed, T: FileTrust](Movable, Verifier):
    """The offline `gh` (see the file's header)."""

    var gh: String
    """The pinned `gh`."""
    var trusted_root: String
    """The Sigstore trusted root, as `gh attestation trusted-root` prints
    it."""
    var home: String
    """The directory `gh` runs in and keeps its state in (made when
    missing)."""
    var exec: Self.X
    """Starts the run of `gh`."""
    var trust: Self.T
    """Judges `gh` and the trusted root before each run."""

    def __init__(out self, gh: String, trusted_root: String, home: String, var exec: Self.X, var trust: Self.T):
        self.gh = gh.copy()
        self.trusted_root = trusted_root.copy()
        self.home = home.copy()
        self.exec = exec^
        self.trust = trust^

    def verify(
        mut self, signer: Signer, file: String, bundle: Optional[String], commit: Commit
    ) raises PortError -> List[Attestation]:
        """Checks `file` against `bundle` (see the file's header). There is
        no online check: a request without a bundle is an error, and nothing
        is run."""
        if not bundle:
            raise PortError(String(WHAT), "the check is offline: it needs the bundle")
        var gh = _absolute(self.gh)
        var root = _absolute(self.trusted_root)
        var home = _absolute(self.home)
        var why = self.trust.check(gh)
        if why:
            raise PortError(String(WHAT), "--gh is not trusted: " + why.value())
        why = self.trust.check(root)
        if why:
            raise PortError(String(WHAT), "--trusted-root is not trusted: " + why.value())
        try:
            make_dirs(home, "make " + home)
        except e:
            raise PortError(String(WHAT), String(e))
        var extra = List[String]()
        extra.append(String("--custom-trusted-root"))
        extra.append(root)
        extra.append(String("--cert-oidc-issuer"))
        extra.append(String(ISSUER))
        extra.append(String("--predicate-type"))
        extra.append(String(PREDICATE))
        var args = verify_args(
            signer,
            _absolute(file),
            Optional[String](_absolute(bundle.value())),
            extra,
            commit,
        )
        var run = Sealed(gh.copy(), args^, env(home), home.copy())
        var ran = _start(self.exec, run, gh)
        if not ran.success:
            raise PortError(String(WHAT), complaint(ran.stderr))
        var value = _parse(ran.stdout)
        return attestations_of(value, String(WHAT))
