# =============================================================================
# hook_prepare.mojo -- the `prepare` step: the settings file is read and checked, the daemon config loaded, the whole `serve`
# command line they make parsed, and then the boot set of the target version is fetched, checked and sealed into
# `<boot_dir>/<version>` by hostkeeper_pxe's `fetch`. The port of crates/hostkeeper-pxe/src/hook/prepare.rs.
# =============================================================================
#
# The order, each refusal named by its class and reason:
#
#   1. `<boot_dir>` is made and locked (`io_failed`, `locked`).
#   2. The settings file (hostkeeper_pxe.settings), `[serve]` with `--dir <boot_dir>/<version>` as the parser of `serve` reads
#      it, `[prepare]` as `PrepareFlags` reads it, and the daemon config `serve`'s `--daemon-config` names, loaded with the
#      daemon's loader: `bad_settings`.
#   3. A directory `<boot_dir>/<version>` that is sealed, of that version, and holds a boot set for every platform asked for is
#      done. One sealed as another version is removed: `wrong_version`.
#   4. The CA bundle is read (`bad_settings`), any other directory is removed, and the fetch runs on the release the params
#      name, with the platforms, `gh` and trusted root of `[prepare]` and the signer and bounds of the daemon config. A refusal
#      is `boot_set_refused` (the fetch has removed what it made), and so is a sealed version other than the target
#      (`wrong_version`, the directory removed).
#
# `HostFetch` is the real `BootFetch`: HTTPS over komira's `http_client` trusting the job's roots, `gh` run by komira's
# `supervisor`, the host's clock; `verifier_of` is the daemon's verifier as the job names it.
#
# Deviations from the Rust: the daemon config is loaded here (`load_daemon_config`: `DaemonConfig::load` is read_trusted, the
# UTF-8 check and `DaemonConfig.parse`), since hostkeeper_config's has no file reading; the CA bundle's PEM blocks are cut out
# of the text here (komira's `pem_decode` reads one block), a block that does not decode is skipped, as the Rust skips it;
# the lines this step writes go to a writer the caller gives.
# =============================================================================

from encoding import pem_decode
from hostkeeper_config.daemon import DaemonConfig
from hostkeeper_package.gh import FileTrust, GhVerifier, OwnedBy, Runner, SystemRunner
from hostkeeper_package.net import HttpsTransport, Timeouts
from hostkeeper_steps._sys import join, read_file
from hostkeeper_steps._text import is_utf8
from hostkeeper_steps.clock import ProcBootId, SystemClock

from hostkeeper_pxe._text import slice
from hostkeeper_pxe.fetch import GH_HOME, VERIFY_DIR, Request, fetch
from hostkeeper_pxe.platform import BootPlatform
from hostkeeper_pxe.seal import Seal
from hostkeeper_pxe.serve_sealed import Sealed
from hostkeeper_pxe.settings import Settings, read as read_settings
from hostkeeper_pxe.trust import read_trusted
from hostkeeper_pxe.hook_boot import remove_tree
from hostkeeper_pxe.hook_flags import (
    CONNECT_TIMEOUT_SECS,
    MAX_REDIRECTS,
    PrepareFlags,
)
from hostkeeper_pxe.hook_host import BootFetch, FetchJob, FetchRefused, Failure, Host
from hostkeeper_pxe.hook_lock import Lock
from hostkeeper_pxe.hook_params import HookParams
from hostkeeper_pxe.hook_systemctl import Systemctl
from hostkeeper_pxe.serve_flags import serve_flags

comptime _BEGIN = "-----BEGIN CERTIFICATE-----"
comptime _END = "-----END CERTIFICATE-----"


def _bad_settings(text: String) -> Failure:
    """Why a step's settings are refused: class `environment`, reason `bad_settings`."""
    return Failure.environment("bad_settings", text)


def _say(mut err: Some[Writer], text: String):
    """Writes one line of the step to `err`."""
    err.write("pxe prepare: ", text, "\n")


struct ConfigLoadError(Copyable, Equatable, Movable, Writable):
    """Why the daemon config was not loaded: the text of the Rust `ConfigError`."""

    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def load_daemon_config(path: String, owner: UInt32) raises ConfigLoadError -> DaemonConfig:
    """Reads the daemon config at `path`, a file `owner` owns that others cannot write (`DaemonConfig::load`)."""
    var bytes: List[UInt8]
    try:
        bytes = read_trusted(path, owner)
    except e:
        raise ConfigLoadError("the daemon config is not a file the host trusts: " + String(e))
    if not is_utf8(Span(bytes)):
        raise ConfigLoadError("the daemon config is not UTF-8 text")
    try:
        return DaemonConfig.parse(String(unsafe_from_utf8=Span(bytes)))
    except e:
        raise ConfigLoadError(String(e))


def tls_roots(path: String) raises Failure -> List[List[UInt8]]:
    """The DER certificates of the PEM bundle at `path`; a bundle that holds none is refused, since no download could
    succeed."""
    var roots = List[List[UInt8]]()
    var text = String()
    try:
        var bytes = read_file(path)
        text = String(from_utf8_lossy=Span(bytes))
    except:
        pass
    var at = 0
    while True:
        var begin = text.find(_BEGIN, at).or_else(-1)
        if begin < 0:
            break
        var end = text.find(_END, begin).or_else(-1)
        if end < 0:
            break
        var stop = end + _END.byte_length()
        try:
            roots.append(pem_decode(slice(text, begin, stop), "CERTIFICATE"))
        except:
            pass
        at = stop
    if len(roots) == 0:
        raise _bad_settings("ca-bundle " + path + ": no certificate could be read")
    return roots^


def platforms_of(named: List[BootPlatform]) -> List[BootPlatform]:
    """The platforms a fetch of `named` (the `platform` array) takes, each once, in the order of their names: both when none
    is named."""
    var all = BootPlatform.all()
    if len(named) == 0:
        return all^
    var taken = List[BootPlatform]()
    for platform in all:
        for one in named:
            if one == platform:
                taken.append(platform)
                break
    return taken^


def _wrong_version(dir: String, found: String, wanted: String) -> Failure:
    """The refusal of a boot set of another version than the one installed."""
    return Failure.release(
        "wrong_version", dir + " holds the boot sets of hostkeeper " + found + ", not " + wanted
    )


def sealed_line(dir: String, seal: Seal) -> String:
    """The line that names a sealed directory."""
    var names = String(" and ").join(seal.platforms.keys)
    return "sealed " + dir + ": hostkeeper " + seal.version + ", Ubuntu " + seal.ubuntu + ", " + names


def _removal(dir: String) raises Failure:
    try:
        remove_tree(dir)
    except e:
        raise Failure.io(dir, e)


def job_of(
    flags: PrepareFlags,
    release: String,
    dir: String,
    config: DaemonConfig,
    var roots: List[List[UInt8]],
    var platforms: List[BootPlatform],
) -> FetchJob:
    """The fetch of `release` into `dir` that `flags` and the loaded daemon config ask for."""
    var request = Request(
        release,
        dir,
        platforms^,
        config.trusted_signers.copy(),
        config.bounds.attestation_timeout_secs,
        config.bounds.max_package_bytes,
        Timeouts(CONNECT_TIMEOUT_SECS, flags.download_timeout_secs),
    )
    return FetchJob(request^, roots^, flags.gh, flags.trusted_root)


def verifier_of[R: Runner, T: FileTrust](job: FetchJob, var runner: R, var trust: T) -> GhVerifier[R, T]:
    """The daemon's verifier as the job names it: its `gh` run by `runner` against its trusted root, in `gh`'s home under the
    new directory, each file checked by `trust` before each run."""
    return GhVerifier[R, T](
        job.gh, job.trusted_root, join(join(job.request.dir, VERIFY_DIR), GH_HOME), runner^, trust^
    )


struct HostFetch(BootFetch, Copyable, Movable):
    """The `BootFetch` of a host: HTTPS over the job's roots, `gh` run as the host, the host's clock."""

    def __init__(out self):
        pass

    def fetch(self, job: FetchJob, owner: UInt32) raises FetchRefused -> Seal:
        """Makes the host's ports and fetches; `owner` must own `gh` and the trusted root."""
        var clock = SystemClock(ProcBootId.host())
        var transport = HttpsTransport.following_redirects(job.roots, MAX_REDIRECTS)
        var verifier = verifier_of(job, SystemRunner(clock.copy()), OwnedBy(owner))
        try:
            return fetch(transport, verifier, clock, job.request)
        except e:
            raise FetchRefused(String(e))


def _prepare_locked[S: Systemctl, F: BootFetch](
    host: Host[S, F], params: HookParams, mut err: Some[Writer]
) raises Failure:
    """The step, with `<boot_dir>` made and locked."""
    var version = params.target.copy()
    var dir = join(params.boot_dir, version)
    var file: Settings
    try:
        file = read_settings(params.settings, host.owner)
    except e:
        raise _bad_settings(String(e))
    var daemon_path: String
    try:
        daemon_path = serve_flags(params.settings, file.serve, dir).daemon_config
    except e:
        raise _bad_settings(params.settings + ": [serve]: " + String(e))
    var flags: PrepareFlags
    try:
        flags = PrepareFlags.parse(file.prepare)
    except e:
        raise _bad_settings(params.settings + ": [prepare]: " + String(e))
    var config: DaemonConfig
    try:
        config = load_daemon_config(daemon_path, host.owner)
    except e:
        raise _bad_settings(daemon_path + ": " + String(e))
    var platforms = platforms_of(flags.platforms)
    var opened = Optional[Sealed]()
    try:
        opened = Optional[Sealed](Sealed.open(dir))
    except:
        pass
    if opened:
        var found = opened.value().version()
        if found != version:
            _removal(dir)
            raise _wrong_version(dir, found, version)
        var complete = True
        for platform in platforms:
            if not opened.value().set(platform):
                complete = False
        if complete:
            _say(err, dir + " is already sealed")
            return
    var roots = tls_roots(flags.ca_bundle)
    _removal(dir)
    var job = job_of(flags, params.release, dir, config, roots^, platforms^)
    var seal: Seal
    try:
        seal = host.fetch.fetch(job, host.owner)
    except why:
        raise Failure.release("boot_set_refused", String(why))
    if seal.version != version:
        _removal(dir)
        raise _wrong_version(dir, seal.version, version)
    _say(err, sealed_line(dir, seal))


def prepare[S: Systemctl, F: BootFetch](
    host: Host[S, F], params: HookParams, mut err: Some[Writer]
) raises Failure:
    """Runs the step."""
    var lock = Lock.create(params.boot_dir)
    _prepare_locked(host, params, err)
    lock.hold()
