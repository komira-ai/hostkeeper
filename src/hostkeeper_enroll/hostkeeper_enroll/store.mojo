# =============================================================================
# store.mojo -- the pki directory, `/etc/updater/pki` (design section 10): the
# host's key and certificates.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/store.rs from `PkiDir` on (the types
# and the port are store_types.mojo, the file layer _files.mojo).
#
#     /etc/updater/pki/             0700
#       .lock                       the store lock (flock), taken for as long as an enroller lives
#       SCHEMA                      "1\n": the layout below; a newer number is refused
#       pending/key                 0600, the key of a host not yet enrolled (PKCS#8 DER)
#       gen-<n>/                    0700, one certificate generation
#         cert.pem                  the host certificate
#         ca.pem                    the CA bundle it came with
#         key                       0600, a hard link of the key it was issued for
#         COMPLETE                  written last: the generation is whole
#       current -> gen-<n>          the newest complete generation, switched by rename
#       RENEW                       0600, empty: root asked for a renewal now (`hostkeeper renew`)
#
# Every file is written by temporary file, fsync, rename and directory fsync, here
# with the file's mode set when it is created so that a key is never readable by
# others, even for a moment. A pki directory made here is fsynced into its
# parent. The root, `pending/` and each generation must be directories (not links)
# owned by the daemon's user, and every key a regular file owned by it and closed
# to group and others; anything else is refused (`StoreError.NOT_PRIVATE`). The
# directories are closed to group and others when they are used.
#
# Opening the store first reads `SCHEMA`, so a newer layout is refused before
# anything in it is touched. It then takes the lock, checks `pending/` and every
# generation directory as above before it looks inside any of them, and finishes
# or discards what a crash left: a generation without `COMPLETE` is removed,
# `current` is pointed at the newest complete generation (or removed when there
# is none), and a pending key is removed only when it reads back equal to the
# newest generation's key (its enrollment finished). Any other pending key, and
# any key that cannot be read, is kept.
#
# A new generation is written in two parts. Its files and `COMPLETE` come first; a
# failure there removes the partial directory and leaves `current` and every key as
# they were. Then `current` is switched: from that rename on the generation is
# published. Removing the pending key after publication is cleanup: a failure there
# is not reported, and the next open finishes it.
#
# `RENEW` is the one file written without the store lock (`PkiDir.ask_renewal`,
# run by `hostkeeper renew` beside the daemon): it is written by the same temporary
# file and rename, so the enroller sees it whole or not at all. It is optional in
# schema 1: a release that does not know it ignores it. Only a regular file counts
# as an ask. The open leaves a temporary file of it alone, since an ask may be
# writing it while the daemon starts; the next ask replaces one a crash left.
#
# Where the port differs from the Rust: a path is a `String`; the lock is the open
# lock file in a `StoreLock`; `fs::exists` and `Path::is_file`, which follow a
# link, are `_files.exists` and `_files.is_file` over the real path.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_config.debug_text import debug_str
from hostkeeper_steps._sys import (
    IoError,
    _fsync,
    _open,
    chmod,
    fsync_dir,
    geteuid,
    join,
    list_names,
    mkdir_p,
    read_text,
    readlink,
    remove_tree,
    rename,
    symlink,
    unlink,
    unlink_if_there,
)

from hostkeeper_enroll._files import (
    as_store,
    cross,
    exists,
    exists_s,
    fsync_dir_s,
    hard_link,
    is_file,
    lstat_s,
    make_dir_0700,
    open_lock,
    parent_of,
    parse_u64,
    read_file_s,
    sorted_ascending,
    take_lock,
    write_durable,
)
from hostkeeper_enroll.store_types import (
    CA,
    CERT,
    COMPLETE,
    CURRENT,
    CURRENT_TMP,
    CurrentPaths,
    Fault,
    FaultGate,
    KEY,
    KeyFrom,
    LOCK,
    PENDING,
    RENEW,
    SCHEMA,
    SCHEMA_FILE,
    Store,
    StoreError,
    StoreLock,
    Stored,
    generation_name,
    generation_number,
    tmp_name,
)


struct PkiDir(Copyable, Movable, Store, Writable):
    """The pki directory on disk."""

    var root: String
    var owner: UInt32
    """The user id every directory and key must belong to."""
    var gate: Optional[FaultGate]
    """Where the tests make it fail; none in production."""

    def __init__(out self, root: String, owner: UInt32, var gate: Optional[FaultGate]):
        self.root = root.copy()
        self.owner = owner
        self.gate = gate^

    @staticmethod
    def new(root: String) -> Self:
        """The pki directory at `root`, owned by the effective user."""
        return Self(root, geteuid(), Optional[FaultGate]())

    @staticmethod
    def host() -> Self:
        """The host's pki directory, `/etc/updater/pki`."""
        return Self.new("/etc/updater/pki")

    def with_owner(var self, uid: UInt32) -> Self:
        """The same directory, expected to be owned by `uid`."""
        self.owner = uid
        return self^

    def with_faults(var self, var gate: FaultGate) -> Self:
        """The same directory, failing wherever `gate` says: the seam of the fault tests."""
        self.gate = Optional[FaultGate](gate^)
        return self^

    def current_paths(self) -> CurrentPaths:
        """The certificate, CA bundle and key of the current generation, through `current`."""
        var current = join(self.root, CURRENT)
        return CurrentPaths(join(current, CERT), join(current, CA), join(current, KEY))

    def ask_renewal(self) raises StoreError -> Optional[UInt64]:
        """Asks the enroller that holds this directory to renew the current generation at its next step, as at the middle of
        its validity: writes `RENEW`, durably, without the store lock, and answers the generation it asks for. Refuses a
        newer schema and a directory that is not the daemon's own (or not there), as an open does. With no current
        generation it writes nothing and answers `None`: the host's enrollment gives it its first."""
        _ = self._read_schema()
        self._check_own(self.root, True)
        var number = self._current_number()
        if not number:
            return Optional[UInt64]()
        var empty = List[UInt8]()
        self._write_durable(self.root, RENEW, Span(empty), 0o600, Optional[Fault]())
        return number

    def write_to(self, mut writer: Some[Writer]):
        writer.write("PkiDir { root: ", debug_str(self.root), ", owner: ", self.owner, ", .. }")

    # ---- private ------------------------------------------------------------

    def _cross(self, fault: Int) raises StoreError:
        try:
            cross(self.gate, Fault(fault))
        except e:
            raise as_store(e)

    def _generation_dir(self, number: UInt64) -> String:
        return join(self.root, generation_name(number))

    def _pending_dir(self) -> String:
        return join(self.root, PENDING)

    def _check_own(self, path: String, dir: Bool) raises StoreError:
        """Refuses `path` unless it is a directory (or, with `dir` false, a regular file) owned by the daemon's user; a key
        must also be closed to group and others."""
        var found = lstat_s(path)
        if not found:
            raise as_store(IoError.os(2))
        var st = found.value()
        var kind_ok = st.kind == FileKind.REGULAR
        if dir:
            kind_ok = st.kind == FileKind.DIRECTORY
        var closed = dir or (st.mode & 0o077 == 0)
        if not (kind_ok and st.uid == self.owner and closed):
            raise StoreError.not_private(path)

    def _own_dir(self, dir: String) raises StoreError:
        """Checks that `dir` is the daemon's own directory and closes it to group and others."""
        self._check_own(dir, True)
        try:
            chmod(dir, 0o700)
        except e:
            raise as_store(e)

    def _make_dir(self, dir: String) raises StoreError:
        """Creates `dir` (mode 0700) when it is missing, fsyncing its parent, then `_own_dir`."""
        if not exists_s(dir):
            var parent = parent_of(dir)
            try:
                mkdir_p(parent)
                make_dir_0700(dir)
                fsync_dir(parent)
            except e:
                raise as_store(e)
        self._own_dir(dir)

    def _read_schema(self) raises StoreError -> Optional[UInt64]:
        """The schema of the directory: `None` when it has no `SCHEMA` yet. Reads only."""
        var text: String
        try:
            text = read_text(join(self.root, SCHEMA_FILE))
        except e:
            if e.kind == IoError.NOT_FOUND:
                return Optional[UInt64]()
            raise as_store(e)
        var parsed = parse_u64(String(text.strip()))
        if parsed:
            var found = parsed.value()
            if found == SCHEMA:
                return Optional[UInt64](SCHEMA)
            if found > SCHEMA:
                raise StoreError.newer_schema(found)
        raise StoreError.bad_schema(text)

    def _read_key(self, path: String) raises StoreError -> List[UInt8]:
        """Reads the key file `path`, which must be the daemon's own."""
        self._check_own(path, False)
        return read_file_s(path)

    def _generations(self) raises IoError -> List[UInt64]:
        """The numbers of the `gen-<n>` directories, ascending; other names are not generations."""
        var names = list_names(self.root)
        var out = List[UInt64]()
        for i in range(len(names)):
            var number = generation_number(names[i])
            if number:
                out.append(number.value())
        return sorted_ascending(out^)

    def _generations_s(self) raises StoreError -> List[UInt64]:
        try:
            return self._generations()
        except e:
            raise as_store(e)

    def _current_number(self) raises StoreError -> Optional[UInt64]:
        """The generation `current` points to, without reading it."""
        var target: String
        try:
            target = readlink(join(self.root, CURRENT))
        except e:
            if e.kind == IoError.NOT_FOUND:
                return Optional[UInt64]()
            raise as_store(e)
        var number = generation_number(target)
        if not number:
            raise StoreError.bad_link(target)
        return number

    def _point_current(self, newest: Optional[UInt64]) raises IoError:
        """Points `current` at generation `newest`, or removes it for `None`."""
        var link = join(self.root, CURRENT)
        var wanted = Optional[String]()
        if newest:
            wanted = Optional[String](generation_name(newest.value()))
        var present = Optional[String]()
        try:
            present = Optional[String](readlink(link))
        except:
            pass
        if present and wanted and present.value() == wanted.value():
            return
        if not present and not wanted:
            return
        if wanted:
            var tmp = join(self.root, CURRENT_TMP)
            _ = unlink_if_there(tmp)
            symlink(wanted.value(), tmp)
            rename(tmp, link)
            cross(self.gate, Fault(Fault.CURRENT_RENAMED))
        else:
            _ = unlink_if_there(link)
        fsync_dir(self.root)

    def _recover(self) raises StoreError:
        """Finishes or discards what a crash left; see the head of this file. Nothing inside `pending/` or a generation is
        touched before it is checked to be the daemon's own directory, so a link can never lead a removal out of the tree."""
        var pending_there = False
        try:
            pending_there = Bool(lstat_s(self._pending_dir()))
        except:
            pass
        if pending_there:
            self._own_dir(self._pending_dir())
        try:
            _ = unlink_if_there(join(self.root, CURRENT_TMP))
            _ = unlink_if_there(join(self._pending_dir(), tmp_name(KEY)))
        except e:
            raise as_store(e)
        var newest = Optional[UInt64]()
        var numbers = self._generations_s()
        for i in range(len(numbers)):
            var number = numbers[i]
            var dir = self._generation_dir(number)
            self._check_own(dir, True)
            if is_file(join(dir, COMPLETE)):
                newest = Optional[UInt64](number)
            else:
                try:
                    remove_tree(dir)
                except e:
                    raise as_store(e)
        try:
            fsync_dir(self.root)
            self._point_current(newest)
        except e:
            raise as_store(e)
        # A pending key is finished when it reads back equal to the newest generation's key; any other pending key, or one
        # that cannot be read, belongs to a request still open.
        if newest:
            var pending = join(self._pending_dir(), KEY)
            var finished = False
            try:
                var held = self._read_key(join(self._generation_dir(newest.value()), KEY))
                var waiting = self._read_key(pending)
                finished = held == waiting
            except:
                finished = False
            if finished:
                try:
                    unlink(pending)
                    fsync_dir(self._pending_dir())
                except e:
                    raise as_store(e)

    def _write_durable(
        self, dir: String, name: String, bytes: Span[UInt8, _], mode: Int, after_rename: Optional[Fault]
    ) raises StoreError:
        """Temporary file created with `mode`, fsync, rename, `after_rename`, directory fsync."""
        try:
            write_durable(dir, name, bytes, mode, self.gate, after_rename)
        except e:
            raise as_store(e)

    def _fill_generation(self, dir: String, cert_pem: String, ca_pem: String, source: String) raises StoreError:
        """The files of generation directory `dir`, then `COMPLETE`."""
        self._write_durable(dir, CERT, cert_pem.as_bytes(), 0o644, Optional[Fault]())
        self._write_durable(dir, CA, ca_pem.as_bytes(), 0o644, Optional[Fault]())
        self._check_own(source, False)
        try:
            hard_link(source, join(dir, KEY))
            fsync_dir(dir)
        except e:
            raise as_store(e)
        self._cross(Fault.GENERATION_FILES)
        var empty = List[UInt8]()
        self._write_durable(dir, COMPLETE, Span(empty), 0o644, Optional[Fault]())
        fsync_dir_s(self.root)

    # ---- the port -----------------------------------------------------------

    def open(self) raises StoreError -> StoreLock:
        var schema = self._read_schema()
        self._make_dir(self.root)
        var file: OwnedFd
        try:
            file = open_lock(join(self.root, LOCK))
        except e:
            raise as_store(e)
        take_lock(file)
        if not schema:
            var text = String(SCHEMA) + "\n"
            self._write_durable(self.root, SCHEMA_FILE, text.as_bytes(), 0o644, Optional[Fault]())
        self._recover()
        return StoreLock.holding(file^)

    def pending_key(self) raises StoreError -> Optional[List[UInt8]]:
        var path = join(self._pending_dir(), KEY)
        if not exists_s(path):
            return Optional[List[UInt8]]()
        self._own_dir(self._pending_dir())
        var key = self._read_key(path)
        self._cross(Fault.PENDING_KEY_REUSED)
        try:
            var fd = _open(path, OpenFlags.READ_ONLY)
            _fsync(fd)
            fsync_dir(self._pending_dir())
            fsync_dir(self.root)
        except e:
            raise as_store(e)
        return Optional[List[UInt8]](key^)

    def write_pending_key(self, pkcs8_der: Span[UInt8, _]) raises StoreError:
        var dir = self._pending_dir()
        self._make_dir(dir)
        self._write_durable(dir, KEY, pkcs8_der, 0o600, Optional[Fault](Fault(Fault.PENDING_KEY_RENAMED)))

    def current(self) raises StoreError -> Optional[Stored]:
        var found = self._current_number()
        if not found:
            return Optional[Stored]()
        var number = found.value()
        var dir = self._generation_dir(number)
        self._check_own(dir, True)
        if not is_file(join(dir, COMPLETE)):
            raise StoreError.incomplete(number)
        var cert_pem: String
        var ca_pem: String
        try:
            cert_pem = read_text(join(dir, CERT))
            ca_pem = read_text(join(dir, CA))
        except e:
            raise as_store(e)
        var key_der = self._read_key(join(dir, KEY))
        return Optional[Stored](Stored(number, dir, cert_pem, ca_pem, key_der^))

    def write_generation(self, cert_pem: String, ca_pem: String, key: KeyFrom) raises StoreError -> Stored:
        var numbers = self._generations_s()
        var number = UInt64(1)
        if len(numbers) > 0:
            var newest = numbers[len(numbers) - 1]
            if newest == UInt64.max:
                raise StoreError.generations_exhausted()
            number = newest + 1
        var dir = self._generation_dir(number)
        var source: String
        if key.kind == KeyFrom.PENDING:
            source = join(self._pending_dir(), KEY)
        else:
            source = join(self._generation_dir(key.number), KEY)
        try:
            make_dir_0700(dir)
        except e:
            raise as_store(e)
        try:
            self._fill_generation(dir, cert_pem, ca_pem, source)
        except error:
            # Not published: the partial generation goes, and a later attempt starts afresh.
            try:
                remove_tree(dir)
            except:
                pass
            raise error.copy()
        try:
            self._point_current(Optional[UInt64](number))
        except e:
            raise as_store(e)
        if key.kind == KeyFrom.PENDING:
            # Published; removing the pending key is cleanup, which the next open finishes.
            try:
                cross(self.gate, Fault(Fault.PUBLISHED))
                unlink(source)
                fsync_dir(self._pending_dir())
            except:
                pass
        var key_der = read_file_s(join(dir, KEY))
        return Stored(number, dir, cert_pem, ca_pem, key_der^)

    def prune(self, used: UInt64) raises StoreError:
        var current = self._current_number()
        if not current or current.value() != used:
            return
        var numbers = self._generations_s()
        for i in range(len(numbers)):
            if numbers[i] < used:
                try:
                    remove_tree(self._generation_dir(numbers[i]))
                except e:
                    raise as_store(e)
        fsync_dir_s(self.root)

    def renewal_asked(self) raises StoreError -> Bool:
        var found = lstat_s(join(self.root, RENEW))
        return Bool(found) and found.value().kind == FileKind.REGULAR

    def clear_renewal(self) raises StoreError:
        try:
            _ = unlink_if_there(join(self.root, RENEW))
        except e:
            raise as_store(e)
        fsync_dir_s(self.root)
