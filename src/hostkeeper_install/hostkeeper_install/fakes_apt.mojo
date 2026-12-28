# =============================================================================
# fakes_apt.mojo -- for tests: a scripted package manager, a fake of the repository installer's tools port that simulates
# apt, dpkg and dpkg-deb on a model.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/support/apt_fake.rs: a repository holding package versions, the host's installed
# packages, and the faults a test injects. It writes the files apt would write (the lists on an update, the package file on a
# download, the tree and the control members on an extraction) and reads the work directory's own files to know which
# repository the run sees and which package files it finds, so what the installer does with files is the real thing. The model
# is `fakes_apt_model`, the answers to each tool are `fakes_apt_verbs`; the host of one test is `fakes_env`.
#
# Deviations from the Rust: `FakeHost` is a handle (its copies share one state, `ArcPointer`), as the Rust is shared by
# reference; a closure given to `edit` is a named setter of the fake (`set_busy`, `set_download`, `set_unmet`, ...), and
# `each_entry` is one setter per field (`set_entries_arch`, ...); the names a test imports of the model are re-exported here
# (`Deb`, `Download`, `Health`, `Sig`, `Answer`, `Call`, `Inst`, `Entry`, `Repo`) and its `out`.
# =============================================================================

from std.memory import ArcPointer

from libc.at_calls import OpenFlags

from hostkeeper_steps.fakes import Notes

from hostkeeper_install._sys import fstat_fd, join, lock_try, open_path, read_file
from hostkeeper_install._text import utf8_lossy
from hostkeeper_install.fakes_apt_model import (
    Answer as _Answer,
    Call as _Call,
    Deb as _Deb,
    Download as _Download,
    Entry as _Entry,
    Health as _Health,
    Inst as _Inst,
    PolicySeen,
    Repo as _Repo,
    RepoSlot,
    Rule,
    Sig as _Sig,
    State,
    UnitDir,
    out as _out,
)
from hostkeeper_install.fakes_apt_verbs import (
    deb_extract,
    deb_field,
    download,
    install,
    mark,
    purge,
    query,
    show,
    show_unit,
    simulate,
    update,
)
from hostkeeper_install.fakes_apt_verbs import served_dir as _served_dir
from hostkeeper_install.repository_policy import POLICY_RC_D
from hostkeeper_install.repository_tools import Run, Tool, ToolError, ToolOutput, Tools

comptime Answer = _Answer
"""What a scripted run answers."""
comptime Call = _Call
"""One run the fake saw."""
comptime Deb = _Deb
"""A package file's model."""
comptime Download = _Download
"""What a download gives."""
comptime Entry = _Entry
"""One package version of a repository's index."""
comptime Health = _Health
"""What a repository does when it is asked."""
comptime Inst = _Inst
"""A package as the host's database holds it."""
comptime Repo = _Repo
"""A repository: how it answers and the versions it lists."""
comptime Sig = _Sig
"""How a repository's signature fails."""


def out(code: Int, stdout: String, stderr: String) -> ToolOutput:
    """A tool's output that exited `code` and printed `stdout` and `stderr`."""
    return _out(code, stdout, stderr)


def served_dir(work_root: String) -> String:
    """The served indexes of the repositories under `work_root`, `served/` beside the work directories."""
    return _served_dir(work_root)


def label_of(run: Run) -> String:
    """The name a run goes by in the fake's record."""
    var first = String()
    if len(run.args) > 0:
        first = run.args[0].copy()
    var update_ = False
    var download_ = False
    var install_ = False
    var simulate_ = False
    for arg in run.args:
        if arg == "update":
            update_ = True
        elif arg == "download":
            download_ = True
        elif arg == "install":
            install_ = True
        elif arg == "--simulate":
            simulate_ = True
    if run.tool == Tool.APT_GET:
        if update_:
            return "apt-get update"
        if download_:
            return "apt-get download"
        if install_ and simulate_:
            return "apt-get simulate"
        if install_:
            return "apt-get install"
        return "apt-get ?"
    if run.tool == Tool.APT_CACHE:
        return "apt-cache show"
    if run.tool == Tool.DPKG_QUERY:
        return "dpkg-query"
    return run.tool.name() + " " + first


struct FakeHost(Copyable, Movable, Tools):
    """The scripted package manager: the model, the faults and the record of the runs, shared by its copies."""

    var _state: ArcPointer[State]
    var _lock_path: String
    var _events: Notes

    def __init__(out self, lock_path: String, events: Notes):
        """A fake whose host-wide installer lock is the file `lock_path`, logging each run to `events`."""
        self._state = ArcPointer[State](State())
        self._lock_path = lock_path.copy()
        self._events = events.copy()

    def watch_units(self, disk: String, spelled: String):
        """Makes `systemctl show` read the unit directory the host names `spelled`, at `disk`."""
        self._state[].units = Optional[UnitDir](UnitDir(disk, spelled))

    def watch_root(self, root: String):
        """Makes each call record the policy file under `root`."""
        self._state[].root = Optional[String](root.copy())

    # ---- the model --------------------------------------------------------------------------------------------------------

    def add_deb(self, deb: Deb):
        """Gives the fake the model of a package file, which no repository lists."""
        self._state[].debs.append(deb.copy())

    def add_file_to_last_deb(self, path: String, mode: Int, text: String):
        """Adds a file to the model of the package file given last."""
        var last = len(self._state[].debs) - 1
        var grown = self._state[].debs[last].copy().file(path, mode, text)
        self._state[].debs[last] = grown^

    def publish(self, uri: String, deb: Deb) -> String:
        """Publishes `deb` in the repository at `uri` (made up when it is the first), answers its pin."""
        var pin = deb.pin()
        self._state[].debs.append(deb.copy())
        var at = self._state[].repo_at(uri)
        if at < 0:
            self._state[].repos.append(RepoSlot(uri, Repo(Health.up(), List[Entry]())))
            at = len(self._state[].repos) - 1
        self._state[].repos[at].repo.entries.append(Entry.of(deb))
        return pin^

    def set_entries_arch(self, arch: String):
        """Changes the architecture of every entry of every repository."""
        for slot in range(len(self._state[].repos)):
            for entry in range(len(self._state[].repos[slot].repo.entries)):
                self._state[].repos[slot].repo.entries[entry].arch = arch.copy()

    def set_entries_size(self, size: UInt64):
        """Changes the size of every entry of every repository."""
        for slot in range(len(self._state[].repos)):
            for entry in range(len(self._state[].repos[slot].repo.entries)):
                self._state[].repos[slot].repo.entries[entry].size = size

    def set_entries_sha256(self, sha256: String):
        """Changes the SHA-256 of every entry of every repository."""
        for slot in range(len(self._state[].repos)):
            for entry in range(len(self._state[].repos[slot].repo.entries)):
                self._state[].repos[slot].repo.entries[entry].sha256 = sha256.copy()

    def set_entries_identity(self, package: String, version: String, arch: String):
        """Changes the package, the version and the architecture of every entry of every repository."""
        for slot in range(len(self._state[].repos)):
            for entry in range(len(self._state[].repos[slot].repo.entries)):
                self._state[].repos[slot].repo.entries[entry].package = package.copy()
                self._state[].repos[slot].repo.entries[entry].version = version.copy()
                self._state[].repos[slot].repo.entries[entry].arch = arch.copy()

    def drop_entries_filename(self):
        """Leaves the `Filename` out of every entry of every repository."""
        for slot in range(len(self._state[].repos)):
            for entry in range(len(self._state[].repos[slot].repo.entries)):
                self._state[].repos[slot].repo.entries[entry].filename = None

    def set_health(self, uri: String, health: Health):
        """What the repository at `uri` does when asked; nothing changes when no test published to it."""
        var at = self._state[].repo_at(uri)
        if at >= 0:
            self._state[].repos[at].repo.health = health.copy()

    def empty_repositories(self):
        """Empties every repository: what a rollback must not need."""
        for slot in range(len(self._state[].repos)):
            self._state[].repos[slot].repo.entries = List[Entry]()

    def clear_repos(self):
        """Forgets every repository, so no URI is served."""
        self._state[].repos = List[RepoSlot]()

    def set_installed(self, package: String, version: String, state: String, held: Bool):
        """Sets `package` as the database holds it."""
        self._state[].set_installed(package, version, state, held)

    def clear_installed(self):
        """Empties the database."""
        self._state[].installed = List[Inst]()

    def remove_installed(self, package: String):
        """Drops `package` from the database."""
        self._state[].remove_installed(package)

    def installed(self, package: String) -> Optional[Inst]:
        """`package` as the database holds it."""
        var at = self._state[].installed_at(package)
        if at < 0:
            return None
        return Optional[Inst](self._state[].installed[at].copy())

    def all_installed(self) -> List[Inst]:
        """The database, sorted by package."""
        return self._state[].installed.copy()

    # ---- the faults -------------------------------------------------------------------------------------------------------

    def set_busy(self, verb: String, tries: UInt32):
        """The package manager's lock is held for `tries` tries of `verb` (`simulate`, `install`, `purge`, `hold`)."""
        self._state[].faults.busy[verb] = tries

    def set_interrupted(self, on: Bool):
        """dpkg was interrupted before the run."""
        self._state[].faults.interrupted = on

    def set_unmet(self, on: Bool):
        """The simulation and the install find an unmet dependency."""
        self._state[].faults.unmet = on

    def set_sim_extra(self, var lines: List[String]):
        """Lines the simulation prints beside its own."""
        self._state[].faults.sim_extra = lines^

    def set_script_fails_for(self, version: String):
        """An install of `version` fails in a maintainer script (status `iF`)."""
        self._state[].faults.script_fails_for = Optional[String](version.copy())

    def set_leaves(self, version: String):
        """An install that exits 0 and leaves `version`."""
        self._state[].faults.leaves = Optional[String](version.copy())

    def set_incomplete(self, on: Bool):
        """An install that exits 0 and leaves the package half-configured."""
        self._state[].faults.incomplete = on

    def set_noop(self, on: Bool):
        """An install that exits 0 and leaves no package."""
        self._state[].faults.noop = on

    def set_purge_refused(self, on: Bool):
        """A purge another package's dependency refuses."""
        self._state[].faults.purge_refused = on

    def set_download(self, mode: Download):
        """What a download gives."""
        self._state[].faults.download = mode

    def set_litter(self, var dirs: List[String]):
        """Directories an update makes in the work directory, beside the lists."""
        self._state[].faults.litter = dirs^

    def set_index_as_link(self, on: Bool):
        """An update leaves the index as a link to the repository's own file, outside the work directory."""
        self._state[].faults.index_as_link = on

    def answer(self, label: String, skip: Int, answer: Answer):
        """Every run with `label` answers `answer` (after `skip` runs that are simulated)."""
        self._state[].rules.append(Rule(label, skip, answer.copy()))

    def cannot_run(self, label: String):
        """Every run with `label` cannot be run at all."""
        self.answer(label, 0, Answer.error(label + " was not found"))

    # ---- the record -------------------------------------------------------------------------------------------------------

    def calls(self) -> List[Call]:
        """Every run so far, in order."""
        return self._state[].calls.copy()

    def labels(self) -> List[String]:
        """The label of every run so far."""
        var out = List[String]()
        for call in self._state[].calls:
            out.append(call.label)
        return out^

    def calls_of(self, label: String) -> List[Call]:
        """The runs with `label`."""
        var out = List[Call]()
        for call in self._state[].calls:
            if call.label == label:
                out.append(call.copy())
        return out^

    def _lock_is_held(self) -> Bool:
        try:
            var file = open_path(self._lock_path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE, 0o666)
            return not lock_try(file)
        except:
            return False

    def _policy(self) -> Optional[PolicySeen]:
        if not self._state[].root:
            return None
        var path = join(self._state[].root.value(), POLICY_RC_D)
        try:
            var text = utf8_lossy(Span(read_file(path)))
            var fd = open_path(path, OpenFlags.PATH)
            return Optional[PolicySeen](PolicySeen(text, fstat_fd(fd).mode & 0o7777))
        except:
            return None

    def run(self, run: Run) raises ToolError -> ToolOutput:
        """Records the run and answers it: a scripted answer first, else the model's."""
        var label = label_of(run)
        var locked = self._lock_is_held()
        var policy = self._policy()
        self._events.add("run " + label)
        self._state[].calls.append(Call(run.copy(), label, locked, policy^))
        for i in range(len(self._state[].rules)):
            if self._state[].rules[i].label != label:
                continue
            if self._state[].rules[i].skip == 0:
                var answer = self._state[].rules[i].answer.copy()
                if answer.failed:
                    raise ToolError(answer.message)
                return answer.result.copy()
            self._state[].rules[i].skip -= 1
        if label == "systemctl show":
            return show_unit(self._state[], run)
        if label == "apt-get update":
            return update(self._state[], run)
        if label == "apt-cache show":
            return show(run)
        if label == "apt-get simulate":
            return simulate(self._state[], run)
        if label == "apt-get download":
            return download(self._state[], run)
        if label == "apt-get install":
            return install(self._state[], run)
        if label == "dpkg --print-architecture":
            return _out(0, "amd64\n", "")
        if label == "dpkg --purge":
            return purge(self._state[], run)
        if label == "dpkg-query":
            return query(self._state[], run)
        if label == "apt-mark hold" or label == "apt-mark unhold":
            return mark(self._state[], run)
        if label == "dpkg-deb --field":
            return deb_field(self._state[], run)
        if label == "dpkg-deb --extract":
            return deb_extract(self._state[], run)
        if label == "systemctl daemon-reload":
            return _out(0, "", "")
        return _out(127, "", "the fake does not know " + label + "\n")
