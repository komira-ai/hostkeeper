# =============================================================================
# fakes_apt_verbs.mojo -- for tests: what the scripted package manager (`fakes_apt`) answers to each tool it knows, on the
# model of `fakes_apt_model`, and its read of a `file:` repository on disk.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/support/apt_fake.rs (the verbs), apt_fake_lock.rs, apt_fake_units.rs and
# apt_mirror.rs. It writes the files apt would write (the lists on an update, the package file on a download, the tree on an
# extraction) and reads the work directory's own files to know which repository the run sees and which package files it
# finds, so what the installer does with files is the real thing.
#
# A `file:` URI no test published to is read as apt reads one, from `dists/<suite>/InRelease` and the uncompressed
# `dists/<suite>/<component>/binary-<arch>/Packages` files below the directory, and a package is downloadable only when the
# file its stanza's `Filename` names is there with the stanza's SHA-256. The package files' contents come from the fake's own
# models, found by that digest.
#
# Deviations from the Rust: the write of a file that fails answers the error's text as the Rust prints it; a read that fails
# is no file, as the Rust `ok()` and `flatten()` take it.
# =============================================================================

from crypto import hex_lower_array_32, sha256
from libc.at_calls import OpenFlags
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError

from hostkeeper_install._sys import (
    chmod_path,
    fstat_fd,
    is_file,
    join,
    list_names,
    lstat,
    mkdir_p,
    mkfifo,
    open_path,
    read_file,
    symlink,
    write_fd,
)
from hostkeeper_install._text import trim, utf8_lossy
from hostkeeper_install.fakes_apt_model import (
    Deb,
    Download,
    Entry,
    Faults,
    Health,
    Inst,
    Node,
    Repo,
    State,
    out,
)
from hostkeeper_install.repository import remove_tree
from hostkeeper_install.repository_tools import Run, ToolOutput


def write_text(path: String, text: String) raises IoError:
    """Writes `text` to the file `path`, made or emptied: `fs::write`."""
    var file = open_path(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o666)
    write_fd(file, text.as_bytes(), path)


def read_text(path: String) raises IoError -> String:
    """The text of the file `path`: `fs::read_to_string`."""
    return utf8_lossy(Span(read_file(path)))


def is_dir(path: String) -> Bool:
    """Whether `path`, a link followed, is a directory: `Path::is_dir`."""
    try:
        var fd = open_path(path, OpenFlags.PATH)
        return fstat_fd(fd).kind == FileKind.DIRECTORY
    except:
        return False


def _resolves(path: String) -> Bool:
    """Whether `path`, a link followed, names something: `fs::metadata(path).is_ok()`."""
    try:
        _ = open_path(path, OpenFlags.PATH)
        return True
    except:
        return False


def _split(text: String, sep: String) -> List[String]:
    var out = List[String]()
    for part in text.split(sep):
        out.append(String(part))
    return out^


def _has(run: Run, word: String) -> Bool:
    for arg in run.args:
        if arg == word:
            return True
    return False


def _last(run: Run) -> String:
    if len(run.args) == 0:
        return String()
    return run.args[len(run.args) - 1].copy()


def work_of(run: Run) -> String:
    """The work directory an apt run names in its options."""
    var sources = String()
    for arg in run.args:
        if arg.startswith("Dir::Etc::SourceParts="):
            sources = String(arg[byte = "Dir::Etc::SourceParts=".byte_length() :])
            break
    if sources.endswith("/sources"):
        return String(sources[byte = : sources.byte_length() - "/sources".byte_length()])
    return sources^


def parent_of(path: String) -> String:
    """The path without its last component."""
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        return String(path[byte=:cut])
    return path.copy()


def served_dir(work_root: String) -> String:
    """The served indexes of the repositories under `work_root`, `served/` beside the work directories."""
    return join(parent_of(work_root), "served")


def uri_of(work: String) -> String:
    """The URI of the one entry the work directory's sources file holds; empty when there is none."""
    try:
        var names = list_names(join(work, "sources"))
        if len(names) == 0:
            return String()
        var text = read_text(join(join(work, "sources"), names[0]))
        for line in _split(text, "\n"):
            if line.startswith("URIs:"):
                return trim(String(line[byte = "URIs:".byte_length() :]))
    except:
        pass
    return String()


def target_of(run: Run) -> Tuple[String, String]:
    """The package and the version of an apt run's last argument, `package=version`."""
    var last = _last(run)
    var cut = last.find("=").or_else(-1)
    if cut < 0:
        return (last^, String())
    return (String(last[byte=:cut]), String(last[byte = cut + 1 :]))


def _served_index(work: String, stem: String, index: String) raises IoError -> String:
    """Where a repository serves the index `index` of `stem` from, beside the work directories: written there, and answered."""
    var served = join(served_dir(parent_of(work)), stem + "_Packages")
    mkdir_p(parent_of(served))
    write_text(served, index)
    return served^


def list_stanzas(work: String) -> List[String]:
    """The stanzas of every index in the work directory's lists."""
    var out = List[String]()
    var names = List[String]()
    try:
        names = list_names(join(work, "lists"))
    except:
        pass
    for name in names:
        if not name.endswith("_Packages"):
            continue
        try:
            var text = read_text(join(join(work, "lists"), name))
            for part in _split(text, "\n\n"):
                if trim(part).byte_length() > 0:
                    out.append(part + "\n")
        except:
            pass
    return out^


def field(stanza: String, key: String) -> Optional[String]:
    """The value of `key` in `stanza`."""
    for line in _split(stanza, "\n"):
        var cut = line.find(": ").or_else(-1)
        if cut >= 0 and String(line[byte=:cut]) == key:
            return Optional[String](String(line[byte = cut + 2 :]))
    return None


def _is(value: Optional[String], want: String) -> Bool:
    return Bool(value) and value.value() == want


def _lists(work: String, package: String, version: String) -> Bool:
    """Whether the work directory's lists hold a stanza of `package` at `version`."""
    for stanza in list_stanzas(work):
        if _is(field(stanza, "Package"), package) and _is(field(stanza, "Version"), version):
            return True
    return False


def busy(mut s: State, verb: String) -> Optional[ToolOutput]:
    """What a tool prints when the lock is held for one more of the tries of `verb`; `None` once those are spent. dpkg says
    it its own way, apt and apt-mark theirs."""
    var left = s.faults.busy.get(verb, UInt32(0))
    if left == 0:
        return None
    s.faults.busy[verb] = left - 1
    if verb != "purge":
        return Optional[ToolOutput](
            out(
                100,
                "",
                "E: Could not get lock /var/lib/dpkg/lock-frontend. It is held by process 4321 (unattended-upgr)\nE: Unable"
                " to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend), is another process using it?\n",
            )
        )
    return Optional[ToolOutput](
        out(2, "", "dpkg: error: dpkg frontend lock was locked by another process with pid 4321\n")
    )


def busy_or_interrupted(mut s: State, verb: String) -> Optional[ToolOutput]:
    """What a tool prints when the lock is held for one more try of `verb`, else when dpkg was interrupted; `None` when
    neither."""
    var held = busy(s, verb)
    if held:
        return held.copy()
    if not s.faults.interrupted:
        return None
    var text = "dpkg was interrupted, you must manually run 'dpkg --configure -a' to correct the problem."
    if verb != "purge":
        return Optional[ToolOutput](out(100, "", "E: " + text + "\n"))
    return Optional[ToolOutput](out(2, "", "dpkg: error: " + text + "\n"))


def show_unit(s: State, run: Run) -> ToolOutput:
    """`systemctl show --property=LoadState,FragmentPath -- <unit>` as systemd answers it: a file or a link in the unit
    directory (where it is on disk, how the host names it) comes first, and a link there whose target is gone leaves the unit
    not found; else the unit file an installed package's tree holds in `usr/lib/systemd/system` or `lib/systemd/system`; else
    not found."""
    var unit = _last(run)
    if s.units:
        var at = join(s.units.value().disk, unit)
        var found = Optional[Bool]()
        try:
            if lstat(at):
                found = Optional[Bool](_resolves(at))
        except:
            pass
        if found:
            if found.value():
                return _answer("loaded", s.units.value().spelled + "/" + unit)
            return _answer("not-found", "")
    var dirs: List[String] = ["usr/lib/systemd/system", "lib/systemd/system"]
    for deb in s.debs:
        var at = s.installed_at(deb.package)
        if at < 0 or s.installed[at].version != deb.version or s.installed[at].state != "i":
            continue
        for dir in dirs:
            var path = dir + "/" + unit
            for entry in deb.tree:
                if entry.path == path:
                    return _answer("loaded", "/" + path)
    return _answer("not-found", "")


def _answer(load: String, path: String) -> ToolOutput:
    return out(0, "LoadState=" + load + "\nFragmentPath=" + path + "\n", "")


# ---- a mirror on disk --------------------------------------------------------------------------------------------------


def _dir_of(uri: String) -> Optional[String]:
    if uri.startswith("file:"):
        return Optional[String](String(uri[byte = "file:".byte_length() :]))
    return None


def _subdirs(dir: String) -> List[String]:
    var found = List[String]()
    try:
        for name in list_names(dir):
            if is_dir(join(dir, name)):
                found.append(join(dir, name))
    except:
        pass
    return found^


def _stanza_field(stanza: String, key: String) -> Optional[String]:
    for line in _split(stanza, "\n"):
        if line.startswith(key + ": "):
            return Optional[String](String(line[byte = key.byte_length() + 2 :]))
    return None


def _entry_of(stanza: String, debs: List[Deb]) -> Optional[Entry]:
    """The entry a stanza of an index lists, when the fake holds a model with its SHA-256."""
    var sha256 = _stanza_field(stanza, "SHA256")
    var package = _stanza_field(stanza, "Package")
    var version = _stanza_field(stanza, "Version")
    var arch = _stanza_field(stanza, "Architecture")
    var size = _stanza_field(stanza, "Size")
    if not (sha256 and package and version and arch and size):
        return None
    var number: UInt64 = 0
    try:
        number = UInt64(atol(size.value()))
    except:
        return None
    for deb in debs:
        if deb.pin() == sha256.value():
            return Optional[Entry](
                Entry(
                    package.value(),
                    version.value(),
                    arch.value(),
                    sha256.value(),
                    number,
                    _stanza_field(stanza, "Filename"),
                    deb.copy(),
                )
            )
    return None


def read_mirror(uri: String, debs: List[Deb]) -> Optional[Repo]:
    """The repository the directory of `uri` holds: none when `uri` is no `file:` URI or no suite there has an `InRelease`."""
    var dir = _dir_of(uri)
    if not dir:
        return None
    var released = False
    var entries = List[Entry]()
    for suite in _subdirs(join(dir.value(), "dists")):
        if not is_file(join(suite, "InRelease")):
            continue
        released = True
        for component in _subdirs(suite):
            for binary in _subdirs(component):
                var text = String()
                try:
                    text = read_text(join(binary, "Packages"))
                except:
                    continue
                for stanza in _split(text, "\n\n"):
                    var entry = _entry_of(stanza, debs)
                    if entry:
                        entries.append(entry.take())
    if not released:
        return None
    return Optional[Repo](Repo(Health.up(), entries^))


def mirror_holds(uri: String, entry: Entry) -> Bool:
    """Whether the directory of `uri` holds the package file `entry` lists, with its SHA-256."""
    var dir = _dir_of(uri)
    if not dir or not entry.filename:
        return False
    try:
        var bytes = read_file(join(dir.value(), entry.filename.value()))
        return hex_lower_array_32(sha256(Span(bytes))) == entry.sha256
    except:
        return False


# ---- the verbs ---------------------------------------------------------------------------------------------------------


def _unreachable(uri: String) -> ToolOutput:
    return out(
        100,
        "",
        "Err:1 "
        + uri
        + " stable InRelease\n  Could not resolve host\nE: Failed to fetch "
        + uri
        + "/dists/stable/InRelease  Could not resolve host\nE: Some index files failed to download. They have been ignored,"
        " or old ones used instead.\n",
    )


def _repo_of(s: State, uri: String) -> Optional[Repo]:
    """The repository at `uri`: a published one, else the one a `file:` directory holds."""
    var at = s.repo_at(uri)
    if at >= 0:
        return Optional[Repo](s.repos[at].repo.copy())
    return read_mirror(uri, s.debs)


def _write_lists(work: String, stem: String, index: String, link: Bool) raises IoError:
    var lists = join(work, "lists")
    var packages = join(lists, stem + "_Packages")
    if not link:
        write_text(packages, index)
    else:
        symlink(_served_index(work, stem, index), packages)
    write_text(join(lists, stem + "_InRelease"), "signed\n")
    write_text(join(lists, "lock"), "")
    write_text(join(join(lists, "partial"), "half"), "x")
    # apt run as root makes `partial/` its sandbox user's, mode 0700; the mode is what a test run by any user can see.
    chmod_path(join(lists, "partial"), 0o700)


def update(s: State, run: Run) -> ToolOutput:
    """`apt-get update`: the lists of the repository the work directory's entry names."""
    var work = work_of(run)
    var uri = uri_of(work)
    var found = _repo_of(s, uri)
    if not found:
        return _unreachable(uri)
    if found.value().health.kind == Health.SIGNATURE:
        return out(100, "", found.value().health.sig.stderr(uri))
    if found.value().health.kind != Health.UP:
        return _unreachable(uri)
    var stem = String()
    for b in uri.as_bytes():
        var c = Int(b)
        if (c >= ord("a") and c <= ord("z")) or (c >= ord("A") and c <= ord("Z")) or (c >= ord("0") and c <= ord("9")):
            stem += chr(c)
        else:
            stem += "_"
    var index = String()
    for entry in found.value().entries:
        index += entry.stanza()
    var failure = String()
    try:
        _write_lists(work, stem, index, s.faults.index_as_link)
    except e:
        failure = String(e)
    for dir in s.faults.litter:
        try:
            mkdir_p(join(work, dir))
        except:
            pass
    if failure.byte_length() > 0:
        return out(100, "", "E: Could not write the lists: " + failure + "\n")
    return out(0, "Reading package lists... Done\n", "")


def show(run: Run) -> ToolOutput:
    """`apt-cache show package=version`: the stanzas of the work directory's lists."""
    var target = target_of(run)
    var found = List[String]()
    for stanza in list_stanzas(work_of(run)):
        if _is(field(stanza, "Package"), target[0]) and _is(field(stanza, "Version"), target[1]):
            found.append(stanza)
    if len(found) == 0:
        return out(100, "", "E: No packages found\n")
    var text = String()
    for i in range(len(found)):
        if i > 0:
            text += "\n"
        text += found[i]
    return out(0, text, "")


def _unmet() -> ToolOutput:
    return out(100, "", "E: Unable to correct problems, you have held broken packages.\n")


def _not_found(package: String, version: String) -> ToolOutput:
    return out(100, "", "E: Version '" + version + "' for '" + package + "' was not found\n")


def simulate(mut s: State, run: Run) -> ToolOutput:
    """`apt-get install --simulate`."""
    var held_out = busy_or_interrupted(s, "simulate")
    if held_out:
        return held_out.take()
    var target = target_of(run)
    var at = s.installed_at(target[0])
    var held = at >= 0 and s.installed[at].held
    var allowed = _has(run, "--allow-change-held-packages")
    if s.faults.unmet or (held and not allowed):
        return _unmet()
    if not _lists(work_of(run), target[0], target[1]):
        return _not_found(target[0], target[1])
    var text = String("NOTE: This is only a simulation!\n")
    text += "Inst " + target[0] + " (" + target[1] + " main [amd64])\n"
    for line in s.faults.sim_extra:
        text += line + "\n"
    text += "Conf " + target[0] + " (" + target[1] + " main [amd64])\n"
    return out(0, text, "")


def _write_in(dir: String, name: String, bytes: Span[UInt8, _]) raises IoError:
    var path = join(dir, name)
    var file = open_path(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o666)
    write_fd(file, bytes, path)


def _put_download(mode: Download, dir: String, deb: Deb) raises IoError:
    var name = deb.file_name()
    var bytes = deb.bytes()
    if mode == Download.WRONG_BYTES:
        _write_in(dir, name, "other bytes".as_bytes())
    elif mode == Download.NO_FILE:
        pass
    elif mode == Download.TWO_FILES:
        _write_in(dir, name, Span(bytes))
        _write_in(dir, "x_other.deb", "x".as_bytes())
    elif mode == Download.UNREADABLE:
        _write_in(dir, name, Span(bytes))
        chmod_path(join(dir, name), 0o000)
    elif mode == Download.NO_ARCHIVES_DIR:
        _write_in(dir, name, Span(bytes))
        remove_tree(dir)
    else:
        _write_in(dir, name, Span(bytes))


def download(s: State, run: Run) -> ToolOutput:
    """`apt-get download package=version`, into the run's directory."""
    var target = target_of(run)
    var work = work_of(run)
    var uri = uri_of(work)
    var published = s.repo_at(uri) >= 0
    var mirrored = Optional[Repo]()
    if not published:
        mirrored = read_mirror(uri, s.debs)
    var repo = Optional[Repo]()
    if published:
        repo = Optional[Repo](s.repos[s.repo_at(uri)].repo.copy())
    elif mirrored:
        repo = Optional[Repo](mirrored.value().copy())
    var entry = Optional[Entry]()
    if repo:
        for candidate in repo.value().entries:
            if candidate.package == target[0] and candidate.version == target[1]:
                entry = Optional[Entry](candidate.copy())
                break
    if entry and mirrored and not mirror_holds(uri, entry.value()):
        var named = String()
        if entry.value().filename:
            named = entry.value().filename.value()
        return out(100, "", "E: Failed to fetch " + uri + "/" + named + "  File not found\n")
    if not entry or not run.working_dir:
        return _not_found(target[0], target[1])
    var mode = s.faults.download
    var name = entry.value().deb.file_name()
    if mode == Download.HASH_FAILURE:
        return out(
            100,
            "",
            "E: Failed to fetch "
            + uri
            + "/pool/"
            + name
            + "  Hash Sum mismatch\n   Hashes of expected file:\n    - SHA256:"
            + entry.value().sha256
            + "\nE: Unable to fetch some archives.\n",
        )
    if mode == Download.UNREACHABLE:
        return out(100, "", "E: Failed to fetch the package  Could not connect\n")
    try:
        _put_download(mode, run.working_dir.value(), entry.value().deb)
    except e:
        return out(100, "", "E: Could not write the package: " + String(e) + "\n")
    return out(0, "", "")


def _archived(s: State, work: String, package: String, version: String) -> Bool:
    """Whether the work directory's archives hold the file of `package` at `version`."""
    try:
        for name in list_names(join(work, "archives")):
            var bytes = List[UInt8]()
            try:
                bytes = read_file(join(join(work, "archives"), name))
            except:
                continue
            for deb in s.debs:
                if deb._bytes == bytes and deb.package == package and deb.version == version:
                    return True
    except:
        pass
    return False


def install(mut s: State, run: Run) -> ToolOutput:
    """`apt-get install --no-download`."""
    var held_out = busy_or_interrupted(s, "install")
    if held_out:
        return held_out.take()
    var target = target_of(run)
    var package = target[0].copy()
    var version = target[1].copy()
    var work = work_of(run)
    if s.faults.unmet:
        return _unmet()
    if not _lists(work, package, version):
        return _not_found(package, version)
    if not _archived(s, work, package, version):
        return out(100, "", "E: Can't download packages: --no-download is set and the archive is not there\n")
    var at = s.installed_at(package)
    var held = at >= 0 and s.installed[at].held
    if s.faults.script_fails_for and s.faults.script_fails_for.value() == version:
        s.set_installed(package, version, "F", held)
        return out(
            100,
            "Setting up " + package + " (" + version + ") ...\n",
            "dpkg: error processing package mdm (--configure):\n installed package post-installation script subprocess"
            " returned error exit status 1\nE: Sub-process /usr/bin/dpkg returned an error code (1)\n",
        )
    if s.faults.noop:
        return out(0, "", "")
    if s.faults.leaves:
        var leaves = s.faults.leaves.value().copy()
        s.set_installed(package, leaves, "i", held)
    elif s.faults.incomplete:
        s.set_installed(package, version, "F", held)
    else:
        s.set_installed(package, version, "i", held)
    return out(0, "Setting up " + package + " (" + version + ") ...\n", "")


def purge(mut s: State, run: Run) -> ToolOutput:
    """`dpkg --purge`."""
    var held_out = busy_or_interrupted(s, "purge")
    if held_out:
        return held_out.take()
    var package = _last(run)
    if s.faults.purge_refused:
        return out(
            1,
            "",
            "dpkg: dependency problems prevent removal of "
            + package
            + ":\n web-ui depends on "
            + package
            + ".\n\ndpkg: error processing package "
            + package
            + " (--purge):\n dependency problems - not removing\n",
        )
    s.remove_installed(package)
    return out(0, "(Reading database ...)\n", "")


def query(s: State, run: Run) -> ToolOutput:
    """`dpkg-query -W`."""
    var package = _last(run)
    var at = s.installed_at(package)
    if at < 0:
        return out(1, "", "dpkg-query: no packages found matching " + package + "\n")
    var desired = String("i")
    if s.installed[at].held:
        desired = "h"
    return out(0, s.installed[at].version + "\t" + desired + s.installed[at].state + " \n", "")


def mark(mut s: State, run: Run) -> ToolOutput:
    """`apt-mark hold` and `unhold`."""
    var held_out = busy(s, "hold")
    if held_out:
        return held_out.take()
    var package = _last(run)
    var hold = len(run.args) > 0 and run.args[0] == "hold"
    var at = s.installed_at(package)
    if at < 0:
        return out(100, "", "E: Can't find the package " + package + "\n")
    s.installed[at].held = hold
    return out(0, package + " set on hold.\n", "")


def _model_of(s: State, run: Run) -> Optional[Deb]:
    if len(run.args) < 2:
        return None
    try:
        var bytes = read_file(run.args[1])
        for deb in s.debs:
            if deb._bytes == bytes:
                return Optional[Deb](deb.copy())
    except:
        pass
    return None


def deb_field(s: State, run: Run) -> ToolOutput:
    """`dpkg-deb --field <file> <field>...`."""
    var deb = _model_of(s, run)
    if not deb:
        return out(2, "", "dpkg-deb: error: not a Debian format archive\n")
    var text = String()
    for i in range(2, len(run.args)):
        var key = run.args[i].copy()
        var value = deb.value().arch.copy()
        if key == "Package":
            value = deb.value().package.copy()
        elif key == "Version":
            value = deb.value().version.copy()
        text += key + ": " + value + "\n"
    return out(0, text, "")


def _extract_into(deb: Deb, root: String) raises IoError:
    for entry in deb.tree:
        var at = root.copy()
        if entry.path.byte_length() > 0:
            at = join(root, entry.path)
        var cut = at.rfind("/").or_else(-1)
        if cut > 0:
            mkdir_p(String(at[byte=:cut]))
        if entry.node.kind == Node.FILE:
            write_text(at, entry.node.text)
            chmod_path(at, entry.node.mode)
        elif entry.node.kind == Node.DIR:
            mkdir_p(at)
            chmod_path(at, entry.node.mode)
        elif entry.node.kind == Node.LINK:
            symlink(entry.node.text, at)
        else:
            mkfifo(at, 0o644)


def deb_extract(s: State, run: Run) -> ToolOutput:
    """`dpkg-deb --extract <file> <dir>`."""
    var deb = _model_of(s, run)
    if not deb or len(run.args) < 3:
        return out(2, "", "dpkg-deb: error: not a Debian format archive\n")
    try:
        _extract_into(deb.value(), run.args[2])
    except e:
        return out(2, "", "dpkg-deb: error: " + String(e) + "\n")
    return out(0, "", "")
