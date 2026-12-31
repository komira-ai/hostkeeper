# =============================================================================
# fakes.mojo -- for tests: a rig for the tests of the version directory, and a `PackageFs` in front of the real one that
# records every call and can fail or crash at any.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/version/support.rs (`Rig`, `Faulty`, `Call`, `me`, `owner_of`, `sha256_hex`,
# `MANIFEST`) for the tests of the version modules. The rest of the Rust tests' support (the apt fakes) is in this module's
# sections for the repository installer.
#
# Deviations from the Rust:
#
#   * `Faulty[H]` is a handle: its copies and the files it makes share one state (`ArcPointer`), as the Rust `Rc` does. Its
#     rules are data (`Matcher`) and its one hook is the trait `CallHook`, run once, after the first call the matcher takes is
#     recorded and before it is made; it is run for the calls of the port, not for the calls of a file it made.
#   * `fail_after(first, n, then, errno)` is the Rust test's own closure as data: the call that is the `n`+1st `first` fails,
#     and so does every call `then` takes after it.
#   * `corrupt` and `dir_mode` of the Rust `Faulty` are not ported: no test of the Mojo port uses them.
# =============================================================================

from std.memory import ArcPointer

from crypto import hex_lower_array_32, sha256
from libc.path_calls import FileKind
from libc.process_calls import getegid, geteuid

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.artifact import trusted_owners
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import join, list_names, lstat, mkdir_p
from hostkeeper_install.version_fs import HostFile, HostFs, Owner, PackageFs, ServiceLock, StagedFile

comptime EIO: Int = 5
"""The errno of an input or output error."""
comptime EACCES: Int = 13
"""The errno of a refused permission."""

comptime SERVICE = "tierstore"
"""The service every test publishes."""
comptime VERSION = "1.5.0"
"""Its version."""

comptime MANIFEST = """schema = 1
name = "tierstore"
version = "1.5.0"
platform = "linux-x86_64"
min_hostkeeper = "0.1.0"
[hook]
command = ["bin/x", "update-hook"]
verify_deadline_secs = 2
[hook.timeout_secs]
prepare = 5
cutover = 1
verify = 1
rollback = 1
cleanup = 1
[[files]]
source = "files/c.conf"
path = "/etc/tierstore/c.conf"
"""
"""The manifest of the tree the format tests publish."""


def sha256_hex(text: String) -> String:
    """The SHA-256 of `text`, as 64 lower-case hex digits."""
    return hex_lower_array_32(sha256(text.as_bytes()))


def me() -> Owner:
    """The running user and group."""
    return Owner(geteuid(), getegid())


def mode_of(path: String) raises IoError -> Int:
    """The permission bits of `path`, a link not followed."""
    return lstat(path).value().mode & 0o7777


def owner_of(path: String) raises IoError -> Tuple[UInt32, UInt32]:
    """The owner and the group of `path`."""
    var found = lstat(path).value()
    return (found.uid, found.gid)


def names_text(names: List[String]) -> String:
    """`names` joined by commas."""
    var out = String()
    for i in range(len(names)):
        if i > 0:
            out += ","
        out += names[i]
    return out^


struct VersionRig(Copyable, Movable):
    """A rig: a packages directory with its real port, in a scratch directory of the test."""

    var root: String
    """The scratch directory."""
    var packages: String
    """The packages directory, `root/packages`."""

    def __init__(out self, root: String, packages: String):
        self.root = root.copy()
        self.packages = packages.copy()

    @staticmethod
    def new(base: String, name: String) raises IoError -> Self:
        """A new empty rig, `name` below `base`; what an earlier run left is removed first."""
        var root = scratch(base, name)
        var packages = join(root, "packages")
        mkdir_p(packages)
        return Self(root, packages)

    def host(self) raises IoError -> HostFs:
        """The real port over the packages directory, owned by the running user."""
        return HostFs.open(self.packages, me())

    def service(self) -> String:
        """`packages/tierstore`."""
        return join(self.packages, SERVICE)

    def listing(self) raises IoError -> List[String]:
        """The names in `packages/tierstore`, sorted; empty when it is not there."""
        try:
            return list_names(self.service())
        except e:
            if e.kind == IoError.NOT_FOUND:
                return List[String]()
            raise e^

    def place_is_open(self) -> Bool:
        """Whether the place of the rig is one the layout's tree check refuses by itself: its scratch directory belongs to
        neither root nor the running user (the layout trusts no other owner), so no version of it can pass the check."""
        try:
            var found = lstat(self.root)
            var owner = found.value().uid
            for trusted in trusted_owners():
                if trusted == owner:
                    return False
            return True
        except:
            return True


struct Call(Copyable, Movable):
    """One call on the port, as `Faulty` records it."""

    comptime READ_DIR: Int = 0
    comptime EXISTS: Int = 1
    comptime CREATE_SERVICE: Int = 2
    comptime LOCK: Int = 3
    comptime CREATE_STAGE: Int = 4
    comptime CREATE_FILE: Int = 5
    comptime WRITE: Int = 6
    comptime FILE_MODE: Int = 7
    comptime FILE_SYNC: Int = 8
    comptime SET_MODE: Int = 9
    comptime SYNC_DIR: Int = 10
    comptime RENAME: Int = 11
    comptime REMOVE_TREE: Int = 12
    var kind: Int
    var path: String
    """The path the call names; the old one of a rename."""
    var to: String
    """The new path of a rename."""
    var mode: Int
    """The mode of `SET_MODE` and `FILE_MODE`."""

    def __init__(out self, kind: Int, path: String, to: String = String(), mode: Int = 0):
        self.kind = kind
        self.path = path.copy()
        self.to = to.copy()
        self.mode = mode

    def writes(self) -> Bool:
        """Whether the call writes: anything but a listing, a look, the lock, and the creation of the service directory, which
        changes nothing when it is there already (the tests that count writes run where it is)."""
        return not (
            self.kind == Self.READ_DIR
            or self.kind == Self.EXISTS
            or self.kind == Self.LOCK
            or self.kind == Self.CREATE_SERVICE
        )


struct Matcher(Copyable, Movable):
    """When `Faulty` fails a call or runs its hook: a call of one of the kinds (any kind when none is given), and each of the
    conditions the matcher was given."""

    var kinds: List[Int]
    var path_suffix: Optional[String]
    var name_prefix: Optional[String]
    var path: Optional[String]
    var to_suffix: Optional[String]
    var mode: Optional[Int]

    def __init__(out self, var kinds: List[Int]):
        self.kinds = kinds^
        self.path_suffix = None
        self.name_prefix = None
        self.path = None
        self.to_suffix = None
        self.mode = None

    @staticmethod
    def of(kind: Int) -> Self:
        """The calls of the kind `kind`."""
        var kinds = List[Int]()
        kinds.append(kind)
        return Self(kinds^)

    @staticmethod
    def of_kinds(kinds: List[Int]) -> Self:
        """The calls of any of the `kinds`."""
        return Self(kinds.copy())

    def with_path_suffix(var self, suffix: String) -> Self:
        """Only a call whose path ends with `suffix`."""
        self.path_suffix = Optional[String](suffix)
        return self^

    def with_name_prefix(var self, prefix: String) -> Self:
        """Only a call whose path's last name starts with `prefix`."""
        self.name_prefix = Optional[String](prefix)
        return self^

    def with_path(var self, path: String) -> Self:
        """Only a call whose path is `path`."""
        self.path = Optional[String](path)
        return self^

    def with_to_suffix(var self, suffix: String) -> Self:
        """Only a rename whose new path ends with `suffix`."""
        self.to_suffix = Optional[String](suffix)
        return self^

    def with_mode(var self, mode: Int) -> Self:
        """Only a call that sets the mode `mode`."""
        self.mode = Optional[Int](mode)
        return self^

    def matches(self, call: Call) -> Bool:
        if len(self.kinds) > 0:
            var found = False
            for kind in self.kinds:
                if kind == call.kind:
                    found = True
            if not found:
                return False
        if self.path_suffix and not call.path.endswith(self.path_suffix.value()):
            return False
        if self.name_prefix:
            var cut = call.path.rfind("/").or_else(-1)
            if not String(call.path[byte = cut + 1 :]).startswith(self.name_prefix.value()):
                return False
        if self.path and call.path != self.path.value():
            return False
        if self.to_suffix and not call.to.endswith(self.to_suffix.value()):
            return False
        if self.mode and call.mode != self.mode.value():
            return False
        return True


trait CallHook(Copyable, Deinitable, Movable):
    """What runs at a call: once, after the first call its matcher takes is recorded and before it is made."""

    def on_call(self, call: Call):
        ...


struct NoHook(CallHook, Copyable, Movable):
    """The hook of a `Faulty` that has none."""

    def __init__(out self):
        pass

    def on_call(self, call: Call):
        pass


struct _State(Movable):
    var calls: List[Call]
    """Every call so far."""
    var crash_at: Int
    """Every call from this index on fails, as if the process had died; -1 for none."""
    var dead: Bool
    var fail: Optional[Matcher]
    """The `fail_nth`th call (from 0) that this takes fails with `fail_errno`; with `every`, every call it takes from there on."""
    var fail_nth: Int
    var fail_errno: Int
    var every: Bool
    var taken: Int
    var first: Optional[Matcher]
    """`fail_after`: the call that is the `after_n`+1st this takes fails, and so does every call `then` takes after it."""
    var after_n: Int
    var then: Optional[Matcher]
    var after_errno: Int
    var seen: Int
    var armed: Bool
    var partial: Bool
    """A write that fails writes the first half of its bytes before it fails."""
    var hook: Optional[Matcher]
    var hooked: Bool
    var mac_rename: Bool
    """A rename of a directory that its owner cannot write fails with `EACCES`, as macOS fails it for a caller that is not
    root."""

    def __init__(out self):
        self.calls = List[Call]()
        self.crash_at = -1
        self.dead = False
        self.fail = None
        self.fail_nth = 0
        self.fail_errno = 0
        self.every = False
        self.taken = 0
        self.first = None
        self.after_n = 0
        self.then = None
        self.after_errno = 0
        self.seen = 0
        self.armed = False
        self.partial = False
        self.hook = None
        self.hooked = False
        self.mac_rename = False


struct _Entry(Movable):
    """What `_enter` found of a call, which `_leave` judges."""

    var index: Int
    var hook_due: Bool
    var failing: Bool
    var nth: Int
    var errno: Int

    def __init__(out self, index: Int, hook_due: Bool, failing: Bool, nth: Int, errno: Int):
        self.index = index
        self.hook_due = hook_due
        self.failing = failing
        self.nth = nth
        self.errno = errno


def _enter(state: ArcPointer[_State], call: Call, hooks: Bool) -> _Entry:
    """Records `call`, and says whether the hook is to run before it is made."""
    var index = len(state[].calls)
    var failing = False
    var nth = 0
    var errno = 0
    if state[].fail and state[].fail.value().matches(call):
        failing = True
        nth = state[].fail_nth
        errno = state[].fail_errno
    var hook_due = (
        hooks and not state[].hooked and Bool(state[].hook) and state[].hook.value().matches(call)
    )
    state[].calls.append(call.copy())
    if hook_due:
        state[].hooked = True
    if state[].crash_at == index:
        state[].dead = True
    return _Entry(index, hook_due, failing, nth, errno)


def _leave(state: ArcPointer[_State], call: Call, entry: _Entry) raises IoError:
    """The failure of the call `entry` found, if it is to fail."""
    if state[].dead:
        raise IoError.other("the process died here")
    if entry.failing:
        var taken = state[].taken
        state[].taken = taken + 1
        if taken == entry.nth or (state[].every and taken >= entry.nth):
            raise IoError.os(entry.errno)
    if state[].first:
        if state[].first.value().matches(call):
            state[].seen += 1
            if state[].seen == state[].after_n + 1:
                state[].armed = True
                raise IoError.os(state[].after_errno)
        elif state[].armed and state[].then.value().matches(call):
            raise IoError.os(state[].after_errno)


struct FaultyFile(StagedFile, Movable):
    """A file `Faulty` made: its calls recorded, and failing where the state says."""

    var _path: String
    var _inner: HostFile
    var _state: ArcPointer[_State]

    def __init__(out self, path: String, var inner: HostFile, state: ArcPointer[_State]):
        self._path = path.copy()
        self._inner = inner^
        self._state = state.copy()

    def write(mut self, bytes: Span[UInt8, _]) raises IoError:
        var call = Call(Call.WRITE, self._path, String(), len(bytes))
        var entry = _enter(self._state, call, False)
        try:
            _leave(self._state, call, entry)
        except e:
            if self._state[].partial:
                try:
                    self._inner.write(bytes[: len(bytes) // 2])
                except:
                    pass
            raise e^
        self._inner.write(bytes)

    def set_mode(mut self, mode: Int) raises IoError:
        var call = Call(Call.FILE_MODE, self._path, String(), mode)
        _leave(self._state, call, _enter(self._state, call, False))
        self._inner.set_mode(mode)

    def sync(mut self) raises IoError:
        var call = Call(Call.FILE_SYNC, self._path)
        _leave(self._state, call, _enter(self._state, call, False))
        self._inner.sync()


struct Faulty[H: CallHook](PackageFs, Movable):
    """The real port with every call recorded, and a failure or a crash where a test asks."""

    comptime File = FaultyFile
    var _inner: HostFs
    var _state: ArcPointer[_State]
    var _hook: Self.H

    def __init__(out self, var inner: HostFs, var hook: Self.H):
        self._inner = inner^
        self._state = ArcPointer[_State](_State())
        self._hook = hook^

    def crash_at(self, at: Int):
        """Every call from index `at` on fails."""
        self._state[].crash_at = at

    def fail(self, matcher: Matcher, nth: Int, errno: Int):
        """The `nth` call that `matcher` takes fails with `errno`."""
        self._state[].fail = Optional[Matcher](matcher.copy())
        self._state[].fail_nth = nth
        self._state[].fail_errno = errno

    def fail_all(self, matcher: Matcher, errno: Int):
        """Every call that `matcher` takes fails with `errno`."""
        self._state[].every = True
        self.fail(matcher, 0, errno)

    def fail_after(self, first: Matcher, n: Int, then: Matcher, errno: Int):
        """The call that is the `n`+1st `first` takes fails with `errno`, and so does every call `then` takes after it."""
        self._state[].first = Optional[Matcher](first.copy())
        self._state[].after_n = n
        self._state[].then = Optional[Matcher](then.copy())
        self._state[].after_errno = errno

    def partial(self):
        """A failing write writes half its bytes first."""
        self._state[].partial = True

    def at(self, matcher: Matcher):
        """Runs the hook once, at the first call `matcher` takes, before the call is made."""
        self._state[].hook = Optional[Matcher](matcher.copy())

    def mac_rename(self):
        """Renames as macOS does for a caller that is not root: a directory without its owner's write bit is not renamed
        (`EACCES`), even to a new name in the same parent. Linux refuses it only when the parent changes, which an unpack
        never does."""
        self._state[].mac_rename = True

    def calls(self) -> List[Call]:
        """Every call so far."""
        var out = List[Call]()
        for call in self._state[].calls:
            out.append(call.copy())
        return out^

    def _call(self, call: Call) raises IoError:
        var entry = _enter(self._state, call, True)
        if entry.hook_due:
            self._hook.on_call(call)
        _leave(self._state, call, entry)

    def read_dir(self, dir: String) raises IoError -> List[String]:
        self._call(Call(Call.READ_DIR, dir))
        return self._inner.read_dir(dir)

    def exists(self, path: String) raises IoError -> Bool:
        self._call(Call(Call.EXISTS, path))
        return self._inner.exists(path)

    def create_service(self, service: String) raises IoError:
        self._call(Call(Call.CREATE_SERVICE, service))
        self._inner.create_service(service)

    def lock(self, service: String) raises IoError -> ServiceLock:
        self._call(Call(Call.LOCK, service))
        return self._inner.lock(service)

    def create_stage(self, service: String) raises IoError -> String:
        self._call(Call(Call.CREATE_STAGE, service))
        return self._inner.create_stage(service)

    def create_file(self, path: String) raises IoError -> FaultyFile:
        self._call(Call(Call.CREATE_FILE, path))
        return FaultyFile(path, self._inner.create_file(path), self._state)

    def set_mode(self, path: String, mode: Int) raises IoError:
        self._call(Call(Call.SET_MODE, path, String(), mode))
        self._inner.set_mode(path, mode)

    def sync_dir(self, path: String) raises IoError:
        self._call(Call(Call.SYNC_DIR, path))
        self._inner.sync_dir(path)

    def rename(self, from_path: String, to_path: String) raises IoError:
        self._call(Call(Call.RENAME, from_path, to_path))
        if self._state[].mac_rename:
            var found = lstat(self._inner.real_path(from_path))
            if not found:
                raise IoError.os(2)
            if found.value().kind == FileKind.DIRECTORY and (found.value().mode & 0o200) == 0:
                raise IoError.os(EACCES)
        self._inner.rename(from_path, to_path)

    def remove_tree(self, path: String) raises IoError:
        self._call(Call(Call.REMOVE_TREE, path))
        self._inner.remove_tree(path)

    def real_path(self, path: String) -> String:
        return self._inner.real_path(path)


def faulty(var host: HostFs) -> Faulty[NoHook]:
    """The real port `host` with every call recorded."""
    return Faulty[NoHook](host^, NoHook())


def faulty_hooked[H: CallHook](var host: HostFs, matcher: Matcher, var hook: H) -> Faulty[H]:
    """The real port `host` with every call recorded, and `hook` run once, at the first call `matcher` takes, before it is
    made."""
    var out = Faulty[H](host^, hook^)
    out.at(matcher)
    return out^
