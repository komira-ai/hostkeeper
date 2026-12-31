# =============================================================================
# hook_kit.mojo -- the doubles and fixtures of the hook tests: the port of crates/hostkeeper-pxe/src/hook/tests/kit.rs.
# =============================================================================
#
# `FakeSystemctl` records each call and answers from a queue (0 when it is empty); the fetch doubles seal a directory
# (`Sealing`), refuse (`Refusing`), record what they are given (`Recording`) or must not be reached (`Unreached`); `Setup` is a
# host's files in a scratch directory (the settings file, the daemon config, the CA bundle and the boot directory, not
# made); `Ended` is what a step ended as, read as the updater reads it; `step`, `reconcile` and `plain` run a step.
#
# Deviations from the Rust: the doubles are handles (copies share what they record, as the Rust's `&` references do); `SPAWN`
# (a mutex held by a step while it runs, so that no program another test starts inherits a directory its `flock` holds) has
# no counterpart, since the tests of one file run one after another in one process; the CA bundle is a fixed certificate
# (komira's `http_core` test root) where the Rust makes one with rcgen; a fetch that must not be called raises `FetchRefused`
# where the Rust panics, which fails the test as well through the step's outcome; the ISO of a sealed set is 64 KiB where the
# serve tests' kit makes one of more than a chunk (the hook never reads it); the lines of `Ended` are counted by their
# newlines.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_hook import Class, Outcome, Step, StepReport
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, chmod, join, list_names, lstat, mkdir_p, readlink

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import Seal, SealedDeb, SealedFile, SealedNetboot, SealedPlatforms, SealedSet
from hostkeeper_pxe.serve_sealed import deb_name, initrd_name, kernel_name, loader_names
from hostkeeper_pxe.testing import bytes_of, scratch, sha256_hex
from hostkeeper_pxe.testing_bundle import signers

from hostkeeper_pxe.hook import run, run_reconcile
from hostkeeper_pxe.hook_host import BootFetch, FetchJob, FetchRefused, Host
from hostkeeper_pxe.hook_systemctl import Systemctl

comptime VERSION = "1.2.3"
"""The version the fake fetch seals."""
comptime SHIM_BYTES: Int = 1500
comptime ISO_BYTES: Int = 65536

comptime CA_PEM = """-----BEGIN CERTIFICATE-----
MIIDOjCCAiKgAwIBAgIUL+tVwI06lBOxNkCi4+ybAbBf6vIwDQYJKoZIhvcNAQEL
BQAwIzEhMB8GA1UEAwwYa29taXJhX2h0dHAgVGVzdCBSb290IENBMB4XDTI2MDkx
NTAwMDAwMFoXDTM2MDkxMjAwMDAwMFowIzEhMB8GA1UEAwwYa29taXJhX2h0dHAg
VGVzdCBSb290IENBMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAz2xx
ZC7stVW5viy1U4Hfg/OuwuieFX3Mh0bmy1M/Oqp/5VmbK9Ej9NWITuGdaDasVdF1
Pwjtf2AAdUBMTj33ic7V6zBv2KJdKz0lX57OAvkXmFte6BzAfH4x9GD50FN0P5lR
IKRqhqPvdWZ/JapzyT9qCHzAnawnyX7Omwg2lIFyAdxEfF78pHlo/bkmGZoNrWme
ZD+EV1U0qn09AXfvOHu0EYmhS1x7UwtB7dXgVSjbd6QLFYtOootOreCRDvNZL4hb
QrEQluWjrC+Jz+aizK1NFubpztpJzikvFltGipJjXfqdegiQ6AWkhntP88/KpcsB
gbOrBsj0IGWf5v92rwIDAQABo2YwZDAdBgNVHQ4EFgQUM2M353qchkPIcADf7MGq
vGUzWbUwHwYDVR0jBBgwFoAUM2M353qchkPIcADf7MGqvGUzWbUwEgYDVR0TAQH/
BAgwBgEB/wIBADAOBgNVHQ8BAf8EBAMCAQYwDQYJKoZIhvcNAQELBQADggEBAGcV
2S2P/mIMXEdqlWiuFtev7J0kR9UH+ArgER2uF/tBYmatuV1yyGYsUib8MU0YgWA7
OPJRXmUh8r0pgQHJcgxb2rWykDOOLSJ3cCY9IHcCs6fHMgocYKYossVYa6zmZgpV
C8tiCepgvvXdsgnyt3qqWApE/tqcp4Mtr5ivsYzjbnu8DBEt4a245sV/qHgAEz77
moB8gb8OiOttvhmrDNkDaNlD85fPlwJLEUTsO4YpgRpsr+Dy4+xle9DeylZ8PSHB
A5SMd2fS+AH2zDU4fjEJzk4XI4ztVlsOnX9fwPJGcgu6tEOBcNyRuod6wSqAkcdv
syLPHd+jRNKe+6wHopk=
-----END CERTIFICATE-----
"""
"""The CA certificate the host's bundle holds."""


def strings(*items: String) -> List[String]:
    """The texts `items`, as a list."""
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def some(text: String) -> Optional[String]:
    """A version given."""
    return Optional[String](text.copy())


def none() -> Optional[String]:
    """A version not given."""
    return Optional[String]()


def expect_list(got: List[String], want: List[String]) raises:
    """Raises unless the lists hold the same texts in the same order."""
    var shown_got = String(" | ").join(got)
    var shown_want = String(" | ").join(want)
    if len(got) != len(want) or shown_got != shown_want:
        raise Error("got [" + shown_got + "], wanted [" + shown_want + "]")


def exists(path: String) -> Bool:
    """Whether anything is at `path` (a link is not followed)."""
    try:
        return Bool(lstat(path))
    except:
        return False


# =============================================================================
# systemctl
# =============================================================================


struct _Calls(Movable):
    var calls: List[String]
    var codes: List[Int]
    var missing: List[Bool]
    var next: Int

    def __init__(out self):
        self.calls = List[String]()
        self.codes = List[Int]()
        self.missing = List[Bool]()
        self.next = 0


struct FakeSystemctl(Systemctl, Copyable, Movable):
    """A `systemctl` that records each call and answers from a queue (0 when it is empty)."""

    var _state: ArcPointer[_Calls]

    def __init__(out self):
        """A `systemctl` that answers 0."""
        self._state = ArcPointer[_Calls](_Calls())

    @staticmethod
    def answering(codes: List[Int]) -> Self:
        """A `systemctl` whose next answers are `codes`."""
        var fake = Self()
        for code in codes:
            fake._state[].codes.append(code)
            fake._state[].missing.append(False)
        return fake^

    @staticmethod
    def answering_one(code: Int) -> Self:
        """A `systemctl` whose next answer is `code`."""
        var codes = List[Int]()
        codes.append(code)
        return Self.answering(codes)

    @staticmethod
    def missing() -> Self:
        """A `systemctl` that cannot be run."""
        var fake = Self()
        fake._state[].codes.append(0)
        fake._state[].missing.append(True)
        return fake^

    def called(self) -> List[String]:
        """The calls made, each as its words."""
        return self._state[].calls.copy()

    def run(self, args: List[String]) raises IoError -> Int:
        self._state[].calls.append(String(" ").join(args))
        var at = self._state[].next
        if at >= len(self._state[].codes):
            return 0
        self._state[].next = at + 1
        if self._state[].missing[at]:
            raise IoError.own(IoError.NOT_FOUND, "no systemctl")
        return self._state[].codes[at]


# =============================================================================
# the fetch
# =============================================================================


struct Fetched(Copyable, Movable):
    """One fetch a test recorded: the directory, the platforms and the release."""

    var dir: String
    var platforms: List[BootPlatform]
    var release: String

    def __init__(out self, dir: String, var platforms: List[BootPlatform], release: String):
        self.dir = dir.copy()
        self.platforms = platforms^
        self.release = release.copy()


struct _Records(Movable):
    var records: List[Fetched]

    def __init__(out self):
        self.records = List[Fetched]()


struct Fetches(Copyable, Movable):
    """The fetches a test records."""

    var _log: ArcPointer[_Records]

    def __init__(out self):
        self._log = ArcPointer[_Records](_Records())

    def push(self, var record: Fetched):
        self._log[].records.append(record^)

    def count(self) -> Int:
        return len(self._log[].records)

    def at(self, index: Int) -> Fetched:
        return self._log[].records[index].copy()


struct Sealing(BootFetch, Copyable, Movable):
    """A fetch that seals the directory of the job for its platforms as version `version`, and records the directory, the
    platforms and the release. The directory must not exist when it is called."""

    var fetches: Fetches
    var version: String

    def __init__(out self, fetches: Fetches, version: String):
        self.fetches = fetches.copy()
        self.version = version.copy()

    def fetch(self, job: FetchJob, owner: UInt32) raises FetchRefused -> Seal:
        if exists(job.request.dir):
            raise FetchRefused("the directory is made by the fetch")
        self.fetches.push(Fetched(job.request.dir, job.request.platforms.copy(), job.request.release))
        var seal: Seal
        try:
            seal = seal_dir(job.request.dir, job.request.platforms)
        except e:
            raise FetchRefused(String(e))
        seal.version = self.version.copy()
        return seal^


struct Unreached(BootFetch, Copyable, Movable):
    """A fetch that must not be called."""

    def __init__(out self):
        pass

    def fetch(self, job: FetchJob, owner: UInt32) raises FetchRefused -> Seal:
        raise FetchRefused("the fetch is not reached")


struct Refusing(BootFetch, Copyable, Movable):
    """A fetch that refuses with `text`."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def fetch(self, job: FetchJob, owner: UInt32) raises FetchRefused -> Seal:
        raise FetchRefused(self.text)


struct _Seen(Movable):
    var lines: List[String]

    def __init__(out self):
        self.lines = List[String]()


struct Recording(BootFetch, Copyable, Movable):
    """A fetch that writes what it is handed on one line (the `gh`, the trusted root, the bounds, the roots) into `seen`,
    notes a daemon config's signer that is not the tests' as the line `signers differ`, and refuses with `stop`."""

    var _seen: ArcPointer[_Seen]

    def __init__(out self):
        self._seen = ArcPointer[_Seen](_Seen())

    def seen(self) -> List[String]:
        """The lines recorded."""
        return self._seen[].lines.copy()

    def fetch(self, job: FetchJob, owner: UInt32) raises FetchRefused -> Seal:
        self._seen[].lines.append(
            "gh "
            + job.gh
            + " root "
            + job.trusted_root
            + " connect "
            + String(job.request.timeouts.connect)
            + " total "
            + String(job.request.timeouts.total)
            + " attestation "
            + String(job.request.attestation_timeout_secs)
            + " deb "
            + String(job.request.max_deb_bytes)
            + " roots "
            + String(len(job.roots))
        )
        if job.request.signers != signers():
            self._seen[].lines.append("signers differ")
        raise FetchRefused("stop")


# =============================================================================
# a sealed directory
# =============================================================================


def iso_name(platform: BootPlatform) -> String:
    """The ISO name of a platform's set."""
    return "ubuntu-26.04.1-live-server-" + platform.deb_arch() + ".iso"


def content(platform: BootPlatform, part: String, length: Int) -> List[UInt8]:
    """The bytes of a sealed file of `platform`: its part's name repeated to `length` bytes."""
    var pattern = bytes_of(part + " of " + platform.as_str() + "; ")
    var out = List[UInt8]()
    for i in range(length):
        out.append(pattern[i % len(pattern)])
    return out^


def _write(dir: String, name: String, bytes: List[UInt8]) raises -> SealedFile:
    """Writes `bytes` as `name` under `dir`, and what the seal says of it."""
    var path = join(dir, name)
    var cut = path.rfind("/").or_else(-1)
    mkdir_p(String(path[byte=:cut]))
    write_bytes(path, bytes)
    return SealedFile(UInt64(len(bytes)), name, sha256_hex(bytes))


def seal_dir(dir: String, platforms: List[BootPlatform]) raises -> Seal:
    """Writes the sealed directory of `platforms` at `dir`, and its seal (of version 1.2.3)."""
    var sets = SealedPlatforms()
    for platform in platforms:
        var loaders = loader_names(platform)
        var deb = _write(dir, deb_name(platform), content(platform, "deb", 300))
        var set = SealedSet(
            SealedDeb(deb.bytes, "c0ffee", deb.name, deb.sha256, "refs/tags/v1.2.3"),
            _write(dir, loaders[1], content(platform, "grub", 700)),
            _write(dir, initrd_name(platform), content(platform, "initrd", 400)),
            _write(dir, iso_name(platform), content(platform, "iso", ISO_BYTES)),
            _write(dir, kernel_name(platform), content(platform, "kernel", 200)),
            _write(dir, loaders[0], content(platform, "shim", SHIM_BYTES)),
        )
        sets.insert(platform.as_str(), set^)
    var seal = Seal(SealedNetboot("c0ffee", String("0") * 64, "refs/tags/v1.2.3"), sets^, 1, "26.04.1", "1.2.3")
    write_bytes(join(dir, "seal.json"), bytes_of(seal.to_json()))
    return seal^


# =============================================================================
# the host's files
# =============================================================================


def _daemon_config() -> String:
    """The daemon config the host holds."""
    return (
        'coordinator = "https://coordinator.example:8443"\n'
        + 'ca_sha256 = "' + String("a") * 64 + '"\n'
        + 'release_channel = "https://releases.example"\n'
        + "[trusted_signers]\n"
        + 'organisation = "example-org"\n'
        + 'workflow = ".github/workflows/artifacts.yml"\n'
        + 'refs = ["refs/heads/main"]\n'
        + "hosted_runner = true\n"
        + "[bounds]\n"
        + "max_package_bytes = 1048576\n"
        + "fetch_timeout_secs = 2100\n"
        + "attestation_timeout_secs = 45\n"
    )


def _write_private(path: String, text: String) raises:
    """Writes `text` to `path` at mode 0600."""
    write_bytes(path, text.as_bytes())
    chmod(path, 0o600)


def settings_text(root: String, config: String, ca: String, extra: String) -> String:
    """The settings file of a router-mode `serve` and the `[prepare]` table with `extra`."""
    return (
        '[serve]\nmode = "router"\naddress = "192.0.2.10"\ncoordinator = "https://192.0.2.1:8444"\n'
        + 'ca-file = "' + join(root, "ca.pem") + '"\n'
        + 'token-file = "' + join(root, "token") + '"\n'
        + 'daemon-config = "' + config + '"\n'
        + 'ssh-authorized-keys = "' + join(root, "keys") + '"\n'
        + "user-id = 65534\ngroup-id = 65534\n[prepare]\n"
        + 'ca-bundle = "' + ca + '"\n'
        + extra
    )


struct Setup(Copyable, Movable):
    """A host's files in a scratch directory: the settings file, the daemon config, the CA bundle, and the boot directory
    (not made)."""

    var root: String
    var owner: UInt32
    var boot: String
    var settings: String

    def __init__(out self, root: String, owner: UInt32, boot: String, settings: String):
        self.root = root.copy()
        self.owner = owner
        self.boot = boot.copy()
        self.settings = settings.copy()

    @staticmethod
    def new(name: String) raises -> Setup:
        var root = scratch("hook-" + name)
        var config = join(root, "hostkeeper.toml")
        _write_private(config, _daemon_config())
        var ca = join(root, "ca.pem")
        _write_private(ca, String(CA_PEM))
        var owner = lstat(config).value().uid
        var settings = join(root, "pxe.toml")
        _write_private(settings, settings_text(root, config, ca, ""))
        return Setup(root, owner, join(root, "boot"), settings)

    def path(self, name: String) -> String:
        """The scratch path of `name`."""
        return join(self.root, name)

    def settings_with(self, extra: String) raises:
        """Rewrites the settings file with `extra` after the `[prepare]` header's keys."""
        self.write_settings(
            settings_text(self.root, self.path("hostkeeper.toml"), self.path("ca.pem"), extra)
        )

    def write_settings(self, text: String) raises:
        """Rewrites the settings file as `text`."""
        _write_private(self.settings, text)

    def params(self, target: Optional[String], previous: Optional[String], extra: String) raises -> String:
        """Writes a params file with the package's params, `target` and `previous` versions, and `extra` lines; returns its
        path."""
        var text = (
            'release = "https://releases.example/v1.2.3"\n'
            + 'settings = "' + self.settings + '"\n'
            + 'boot_dir = "' + self.boot + '"\n'
            + 'unit = "pxe.service"\n'
        )
        if target:
            text += '"updater.target_version" = "' + target.value() + '"\n'
        if previous:
            text += '"updater.previous_version" = "' + previous.value() + '"\n'
            text += '"updater.previous_release" = "/var/lib/hostkeeper/packages/pxe/' + previous.value() + '"\n'
        text += extra
        return self.params_text(text)

    def params_text(self, text: String) raises -> String:
        """Writes `text` as the params file."""
        var path = self.path("params.toml")
        write_bytes(path, text.as_bytes())
        return path^

    def seal(self, version: String, platforms: List[BootPlatform]) raises -> Seal:
        """A sealed boot set of `platforms` in `<boot>/<version>`, as the fetch makes."""
        return seal_dir(join(self.boot, version), platforms)

    def versions(self, versions: List[String]) raises:
        """Makes the boot directory and the version directories `versions`, each holding a file."""
        for version in versions:
            mkdir_p(join(self.boot, version))
            write_bytes(join(join(self.boot, version), "seal.json"), String("{}").as_bytes())

    def current(self) -> Optional[String]:
        """What `current` points at, if it is a link."""
        try:
            return Optional[String](readlink(join(self.boot, "current")))
        except:
            return None

    def listing(self) raises -> List[String]:
        """The names in the boot directory, sorted."""
        return list_names(self.boot)


# =============================================================================
# what a step ended as
# =============================================================================


struct Ended(Copyable, Movable, Writable):
    """What a step ended as."""

    var code: Int
    var stdout: String
    var err: String

    def __init__(out self, code: Int, out_text: String, err_text: String):
        self.code = code
        self.stdout = out_text.copy()
        self.err = err_text.copy()

    def report(self) raises -> StepReport:
        """The report on the last line of standard output."""
        try:
            return StepReport.from_stdout(self.stdout)
        except e:
            raise Error("a report on standard output: " + String(e) + "; " + String(self))

    def refused(self, code: Outcome, class_: Class, reason: String) raises -> String:
        """Asserts a failure or deferral of `class_` and `reason` with `code`, and the text of standard error and of the
        report's detail; returns the detail."""
        if self.code != code.code():
            raise Error("the exit status is not " + String(code.code()) + ": " + String(self))
        var report = self.report()
        if report.class_ != class_:
            raise Error("the class is not " + String(class_) + ": " + String(self))
        if not report.reason or report.reason.value() != reason:
            raise Error("the reason is not " + reason + ": " + String(self))
        if not report.reversible:
            raise Error("the step says it is not reversible: " + String(self))
        if not report.detail:
            raise Error("no detail: " + String(self))
        var detail = report.detail.value().copy()
        if self.err.count("\n") != 1:
            raise Error("standard error is not one line: " + String(self))
        if not self.err.endswith(": " + detail + "\n"):
            raise Error("standard error does not end with the detail: " + String(self))
        return detail^

    def succeeded(self) raises:
        """Asserts success with nothing on standard output."""
        if self.code != 0 or self.stdout.byte_length() != 0:
            raise Error("the step did not succeed: " + String(self))

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Ended { code: ", self.code, ", out: ", self.stdout, ", err: ", self.err, " }")


def step[S: Systemctl, F: BootFetch](setup: Setup, which: Step, params: String, systemctl: S, fetch: F) -> Ended:
    """Runs `which` with the params file `params`, as `setup`'s owner, over `systemctl` and `fetch`."""
    var host = Host[S, F](setup.owner, systemctl.copy(), fetch.copy())
    var out = String()
    var err = String()
    var code = run(host, which, params, Optional[String](), out, err)
    return Ended(code, out, err)


def reconcile[S: Systemctl, F: BootFetch](setup: Setup, params: String, systemctl: S, fetch: F) -> Ended:
    """Runs the boot step `reconcile` with the params file `params`, as `setup`'s owner, over `systemctl` and `fetch`."""
    var host = Host[S, F](setup.owner, systemctl.copy(), fetch.copy())
    var out = String()
    var err = String()
    var code = run_reconcile(host, params, out, err)
    return Ended(code, out, err)


def plain[S: Systemctl](setup: Setup, which: Step, params: String, systemctl: S) -> Ended:
    """Runs a step that uses no fetch."""
    return step(setup, which, params, systemctl, Unreached())
