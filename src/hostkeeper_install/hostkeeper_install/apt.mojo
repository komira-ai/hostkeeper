# =============================================================================
# apt.mojo -- the `apt` backend of the repository installer (packages-repositories.md sections 4.1 to 4.6): Debian, Ubuntu
# and their derivatives.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/repository/apt/mod.rs. Every apt run works in the service's work directory and
# passes, on its command line (which wins over `/etc/apt/apt.conf.d/`), the options of section 4.2 (`options`): the work
# directory's copy of the one entry as the only source, no trusted key but the entry's `Signed-By` keyring, no preference,
# the lists and the archives in the work directory and no package cache, no unauthenticated or insecure repository, no
# recommends or suggests, and the dpkg lock's timeout: the step's bound, but for the install, which waits for the lock up to
# the installer's `lock_wait_secs` and is bounded by the step's bound and that wait together. Only `apt-get update` and
# `apt-get download` reach the network, confined to the work directory; every other run is offline.
#
# The two runs that run package scripts, the install and the purge, are given the environment of `scripts`: no question
# asked, and needrestart's apt hook suspended, so that no hook of the package manager restarts a service while the update
# moves it (the update starts and stops the service's units itself, in its own order).
#
# What a run keeps is root's alone: every directory this backend makes is 0700 and every file it writes or copies 0600, from
# its creation, since a package may carry a secret and its `.deb` holds that file as it is. So apt is told to run as root
# throughout (`APT::Sandbox::User=root`): its sandbox user (`_apt`) could not read a private repository's mirror or write a
# closed work directory, and apt would fall back to root by itself, with a notice. Each run is a transient unit that sees the
# system read-only and may write only the work directory (`repository_launcher`), and every index is checked against the
# entry's keyring.
#
#   | Work directory                                    | Version directory's `apt/` |
#   |---------------------------------------------------|----------------------------|
#   | `sources/<repository>.sources`                    | `<repository>.sources`     |
#   | `lists/` (the suite's `InRelease` and `Packages`) | `lists/`                   |
#   | `archives/<file>.deb`                             | `archives/<file>.deb`      |
#   | `empty/` (no key, no preference)                  |                            |
#
# Deviations from the Rust: `Apt` implements `OrderBackend` (the two things an order asks of a backend) and has the
# commands of the Rust trait `Backend` as its own methods, there being no other backend; the tools port is a type parameter of
# each command; the run's failure to start is `Failure` where the Rust wraps it, and the file errors are `IoError`.
# =============================================================================

from libc.at_calls import OpenFlags

from hostkeeper_release.installer import Installer
from hostkeeper_steps._sys import IoError

from hostkeeper_config import debug_str
from hostkeeper_install._path import file_name
from hostkeeper_install._sys import chmod_fd, is_file, join, list_names, mkdir_p, open_path, read_up_to, write_fd
from hostkeeper_install._text import trim, utf8_lossy
from hostkeeper_install.apt_parse import (
    download as parse_download,
    fields as parse_fields,
    hold as parse_hold,
    install as parse_install,
    installed as parse_installed,
    purge as parse_purge,
    simulate as parse_simulate,
    stanza as parse_stanza,
    update as parse_update,
)
from hostkeeper_install.apt_version import is_package, is_version
from hostkeeper_install.repository import OrderBackend
from hostkeeper_install.repository_backend import Fields, Installed, Purged, Stanza
from hostkeeper_install.repository_config import Repository
from hostkeeper_install.repository_outcome import Failure, Reason
from hostkeeper_install.repository_tools import Run, Tool, ToolOutput, Tools

comptime SOURCES = "sources"
"""The directory of a work directory that holds the entry."""
comptime EMPTY = "empty"
"""The directory of a work directory that holds no key and no preference."""
comptime LISTS = "lists"
"""The directory of a work directory that holds the indexes."""
comptime ARCHIVES = "archives"
"""The directory of a work directory that holds the package files."""
comptime PARTIAL = "partial"
"""The directory apt downloads into, below `lists` and `archives`."""

comptime DIR_MODE: Int = 0o700
"""The mode of a directory this backend makes."""
comptime FILE_MODE: Int = 0o600
"""The mode of a file this backend writes or copies."""
comptime _CHUNK: UInt64 = 65536
"""How many bytes a copy takes at a time."""


def NOT_KEPT() -> List[String]:
    """What apt keeps in its lists directory beside the indexes, which is not copied."""
    var out: List[String] = ["lock", "partial", "auxfiles"]
    return out^


def options(work: String, lock_secs: UInt64) -> List[String]:
    """The options of section 4.2 every apt run in `work` passes, the dpkg lock's timeout `lock_secs`, each as `-o` and the
    option."""
    var all: List[String] = [
        "Dir::Etc::SourceList=/dev/null",
        "Dir::Etc::SourceParts=" + work + "/" + SOURCES,
        "Dir::Etc::Trusted=/dev/null",
        "Dir::Etc::TrustedParts=" + work + "/" + EMPTY,
        "Dir::Etc::Preferences=/dev/null",
        "Dir::Etc::PreferencesParts=" + work + "/" + EMPTY,
        "Dir::State::Lists=" + work + "/" + LISTS,
        "Dir::Cache::Archives=" + work + "/" + ARCHIVES,
        "Dir::Cache::pkgcache=",
        "Dir::Cache::srcpkgcache=",
        "APT::Get::AllowUnauthenticated=false",
        "Acquire::AllowInsecureRepositories=false",
        "Acquire::AllowDowngradeToInsecureRepositories=false",
        "APT::Install-Recommends=false",
        "APT::Install-Suggests=false",
        "DPkg::Lock::Timeout=" + String(lock_secs),
        "APT::Sandbox::User=root",
    ]
    var out = List[String]()
    for option in all:
        out.append("-o")
        out.append(option)
    return out^


def _pinned(package: String, version: String) -> String:
    """`package=version`, as apt names one version."""
    return package + "=" + version


def _with_options(tool: Tool, work: String, lock_secs: UInt64, bound: UInt64, rest: List[String]) -> Run:
    """An apt run in `work` bounded by `bound`, whose options wait `lock_secs` for the lock."""
    var args = options(work, lock_secs)
    args.extend(rest.copy())
    return Run.offline(tool, args^, bound)


def _apt(tool: Tool, work: String, bound: UInt64, rest: List[String]) -> Run:
    """An apt run in `work`: the options, then `rest`, the lock waited for within its `bound`."""
    return _with_options(tool, work, bound, bound, rest)


def _locking(tool: Tool, work: String, bound: UInt64, lock_secs: UInt64, rest: List[String]) -> Run:
    """An apt run in `work` that waits up to `lock_secs` for the dpkg lock on top of its `bound`."""
    var total = bound + lock_secs
    if total < bound:
        total = 0xFFFFFFFFFFFFFFFF
    return _with_options(tool, work, lock_secs, total, rest)


def _scripts(run: Run) -> Run:
    """`run`, a run that runs package scripts (the install, the purge), with their environment: `DEBIAN_FRONTEND=
    noninteractive`, so that no script asks a question; `NEEDRESTART_SUSPEND=1`, which needrestart's apt hook
    (`DPkg::Post-Invoke`, `/usr/lib/needrestart/apt-pinvoke`) reads as "do not run", so it does not restart the services whose
    binaries the install replaced while the update drains one of them and starts another; and `NEEDRESTART_MODE=l`, so that
    a needrestart that runs all the same (one that does not read the first) lists what it would restart and restarts nothing.
    """
    return (
        run.with_env("DEBIAN_FRONTEND", "noninteractive")
        .with_env("NEEDRESTART_SUSPEND", "1")
        .with_env("NEEDRESTART_MODE", "l")
    )


def _run[T: Tools](tools: T, call: Run) raises Failure -> ToolOutput:
    """Runs `call`, a tool that could not run being the host's failure."""
    try:
        return tools.run(call)
    except e:
        raise Failure(Reason.IO_ERROR, call.tool.name() + " could not be run: " + String(e))


def _make_dirs(dirs: List[String]) raises IoError:
    """Makes the directories of `dirs`, each with its missing parents, mode `DIR_MODE` (a umask can only take bits away from
    it); an existing one is left as it is."""
    for dir in dirs:
        mkdir_p(dir, DIR_MODE)


def _write_closed(to: String, bytes: Span[UInt8, _]) raises IoError:
    """Writes `bytes` to the new file `to`, created `FILE_MODE` and set so after, whatever the umask: a file apt or dpkg then
    reads as root."""
    var file = open_path(to, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, FILE_MODE)
    write_fd(file, bytes, to)
    chmod_fd(file, FILE_MODE)


def _copy_closed(source: String, to: String) raises IoError:
    """Copies the file `source` to the new file `to` (`_write_closed`), a piece at a time."""
    var from_fd = open_path(source, OpenFlags.READ_ONLY)
    var file = open_path(to, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, FILE_MODE)
    while True:
        var piece = read_up_to(from_fd, _CHUNK)
        if len(piece) == 0:
            break
        write_fd(file, Span(piece), to)
    chmod_fd(file, FILE_MODE)


def _kept(name: String) -> Bool:
    """Whether a file of apt's lists directory is one a copy keeps."""
    for skip in NOT_KEPT():
        if name == skip:
            return False
    return True


def _copy_files(source: String, to: String) raises IoError:
    """Copies every regular file of `source` that is not in `NOT_KEPT` into `to`, a link to a regular file as the file's
    bytes: apt leaves an uncompressed index of a `file:` repository as a link to the repository's own file, which a later
    `activate` must not need. An entry that cannot be read is not copied, and the install that needs it then fails."""
    for name in list_names(source):
        if is_file(join(source, name)) and _kept(name):
            _copy_closed(join(source, name), join(to, name))


struct Apt(Copyable, Movable, OrderBackend):
    """The `apt` backend."""

    def __init__(out self):
        pass

    def installer(self) -> Installer:
        return Installer.APT

    def check_names(self, package: String, version: String) -> Optional[String]:
        """The manager's own grammars of a package's name and version; the text names the field when one is refused."""
        if not is_package(package):
            return Optional[String]("the package " + debug_str(package) + " is not a dpkg package name")
        if not is_version(version):
            return Optional[String]("the package version " + debug_str(version) + " is not a dpkg version")
        return None

    def architecture[T: Tools](self, tools: T, bound: UInt64) raises Failure -> String:
        """The host's architecture, as the manager names it (`amd64`)."""
        var args: List[String] = ["--print-architecture"]
        var call = Run.offline(Tool.DPKG, args^, bound).writing(List[String]())
        var output = _run(tools, call)
        var text = trim(utf8_lossy(Span(output.stdout)))
        var named = text.byte_length() > 0
        for b in text.as_bytes():
            var c = Int(b)
            if not ((c >= ord("a") and c <= ord("z")) or (c >= ord("0") and c <= ord("9")) or c == ord("-")):
                named = False
        if output.succeeded() and named:
            return text^
        raise Failure(Reason.IO_ERROR, "dpkg --print-architecture: " + output.last_line())

    def prepare(self, work: String, repository: Repository) raises IoError:
        """Makes the work directory `work` (empty and owned by the daemon) see `repository` alone."""
        var dirs: List[String] = [
            join(work, SOURCES),
            join(work, EMPTY),
            join(join(work, LISTS), PARTIAL),
            join(join(work, ARCHIVES), PARTIAL),
        ]
        _make_dirs(dirs)
        _write_closed(join(join(work, SOURCES), repository.name + ".sources"), repository.text.as_bytes())

    def update[T: Tools](self, tools: T, work: String, bound: UInt64) raises Failure:
        """Fetches and verifies the repository's index into `work`. One of the two fetch commands."""
        var rest: List[String] = ["update", "--error-on=any"]
        var paths: List[String] = [work]
        var call = _apt(Tool.APT_GET, work, bound, rest).fetching().writing(paths)
        parse_update(_run(tools, call))

    def stanza[
        T: Tools
    ](
        self, tools: T, work: String, package: String, version: String, architecture: String, bound: UInt64
    ) raises Failure -> Optional[Stanza]:
        """The index's stanza of `package` at `version` for `architecture` (or the manager's architecture-free one); `None`
        when it lists none."""
        var rest: List[String] = ["show", _pinned(package, version)]
        var paths: List[String] = [work]
        var call = _apt(Tool.APT_CACHE, work, bound, rest).writing(paths)
        return parse_stanza(_run(tools, call), package, version, architecture)

    def simulate[
        T: Tools
    ](self, tools: T, work: String, package: String, version: String, bound: UInt64) raises Failure:
        """The dependency check before anything is downloaded: the install of `package` at `version` from `work` must change
        no other package."""
        var rest: List[String] = [
            "install",
            "--simulate",
            "-y",
            "--allow-downgrades",
            "--allow-change-held-packages",
            _pinned(package, version),
        ]
        var paths: List[String] = [work]
        var call = _apt(Tool.APT_GET, work, bound, rest).writing(paths)
        parse_simulate(_run(tools, call), package)

    def download[
        T: Tools
    ](self, tools: T, work: String, package: String, version: String, bound: UInt64) raises Failure -> String:
        """Downloads the package file into `work`, checked against the index; answers its path. The other fetch command."""
        var archives = join(work, ARCHIVES)
        var rest: List[String] = ["download", _pinned(package, version)]
        var paths: List[String] = [work]
        var call = _apt(Tool.APT_GET, work, bound, rest).fetching().writing(paths).in_dir(archives)
        parse_download(_run(tools, call))
        var names: List[String]
        try:
            names = list_names(archives)
        except e:
            raise Failure(Reason.IO_ERROR, "the archives directory: " + String(e))
        var debs = List[String]()
        for name in names:
            if name.endswith(".deb") and name.byte_length() > 4 and is_file(join(archives, name)):
                debs.append(join(archives, name))
        if len(debs) == 1:
            return debs[0].copy()
        raise Failure(
            Reason.FETCH_FAILED, "apt-get download left " + String(len(debs)) + " package files, not one"
        )

    def fields[T: Tools](self, tools: T, file: String, bound: UInt64) raises Failure -> Fields:
        """The control fields of the package file `file`."""
        var args: List[String] = ["--field", file, "Package", "Version", "Architecture"]
        var call = Run.offline(Tool.DPKG_DEB, args^, bound).writing(List[String]())
        return parse_fields(_run(tools, call))

    def extract[T: Tools](self, tools: T, file: String, tree: String, bound: UInt64) raises Failure:
        """Extracts the package's files into the empty directory `tree`, running no script."""
        var args: List[String] = ["--extract", file, tree]
        var paths: List[String] = [tree]
        var call = Run.offline(Tool.DPKG_DEB, args^, bound).writing(paths)
        var output = _run(tools, call)
        if not output.succeeded():
            raise Failure(Reason.MANIFEST_INVALID, "the package cannot be extracted: " + output.last_line())

    def meta_dir(self) -> String:
        """The directory of the version directory the backend keeps its copy in."""
        return "apt"

    def keep(self, work: String, file: String, meta: String, repository: String) raises IoError:
        """Copies what a later `activate` needs (the entry, the verified index and the package `file`) from `work` into the
        version directory's `meta`."""
        var dirs: List[String] = [join(meta, LISTS), join(meta, ARCHIVES)]
        _make_dirs(dirs)
        var sources = repository + ".sources"
        _copy_closed(join(join(work, SOURCES), sources), join(meta, sources))
        _copy_files(join(work, LISTS), join(meta, LISTS))
        var name = file_name(file)
        if not name:
            raise IoError.other("the package file has no name")
        _copy_closed(file, join(join(meta, ARCHIVES), name.value()))

    def restore(self, meta: String, work: String) raises IoError:
        """Fills the empty work directory `work` from a version directory's `meta`, so the install finds the index and the
        package with no fetch."""
        var dirs: List[String] = [
            join(work, SOURCES),
            join(work, EMPTY),
            join(join(work, LISTS), PARTIAL),
            join(join(work, ARCHIVES), PARTIAL),
        ]
        _make_dirs(dirs)
        _copy_files(meta, join(work, SOURCES))
        _copy_files(join(meta, LISTS), join(work, LISTS))
        _copy_files(join(meta, ARCHIVES), join(work, ARCHIVES))

    def install[
        T: Tools
    ](
        self, tools: T, work: String, package: String, version: String, bound: UInt64, lock_wait_secs: UInt64
    ) raises Failure:
        """Installs `package` at `version` from `work`, with no download: an upgrade, a downgrade or the same version again.
        The package manager waits up to `lock_wait_secs` for its lock, on top of `bound`; a lock still held then is
        `package_manager_busy`."""
        var rest: List[String] = [
            "-o",
            "Acquire::Check-Valid-Until=false",
            "-o",
            "Dpkg::Options::=--force-confdef",
            "-o",
            "Dpkg::Options::=--force-confold",
            "install",
            "-y",
            "--no-download",
            "--allow-downgrades",
            "--allow-change-held-packages",
            _pinned(package, version),
        ]
        var call = _scripts(_locking(Tool.APT_GET, work, bound, lock_wait_secs, rest))
        parse_install(_run(tools, call))

    def installed[T: Tools](self, tools: T, package: String, bound: UInt64) raises Failure -> Optional[Installed]:
        """`package` as the host's database shows it; `None` when it is not installed."""
        var args: List[String] = ["-W", "-f=${Version}\\t${db:Status-Abbrev}\\n", package]
        var call = Run.offline(Tool.DPKG_QUERY, args^, bound).writing(List[String]())
        return parse_installed(_run(tools, call))

    def hold[T: Tools](self, tools: T, package: String, hold: Bool, bound: UInt64) raises Failure:
        """Holds (`True`) or releases (`False`) `package`, so nothing else upgrades it: one try, a lock held being
        `package_manager_busy` (the installer waits, `repository_wait`)."""
        var verb = String("unhold")
        if hold:
            verb = "hold"
        var args: List[String] = [verb, package]
        parse_hold(_run(tools, Run.offline(Tool.APT_MARK, args^, bound)))

    def purge[T: Tools](self, tools: T, package: String, bound: UInt64) raises Failure -> Purged:
        """Purges `package`, its configuration files with it, whatever version is installed: one try, a lock held being
        `Purged.BUSY` (the installer waits, `repository_wait`)."""
        var args: List[String] = ["--purge", package]
        var output = _run(tools, _scripts(Run.offline(Tool.DPKG, args^, bound)))
        if parse_purge(output):
            return Purged.done()
        return Purged.busy(output.last_line())
