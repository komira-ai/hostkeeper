# =============================================================================
# test_version_host_fs.mojo -- the production port of the publish (`HostFs`): plain names only,
# no link followed, everything created afresh and given to its owner.
# =============================================================================
#
# The port of the two tests of the production port of
# crates/hostkeeper-install/tests/version/formats.rs
# (`the_host_port_takes_plain_paths_and_follows_no_link` and
# `what_the_host_port_creates_is_given_to_its_owner`, under their names). A path is a String
# relative to the packages directory; the Rust `Box<dyn StagedFile>` is the `StagedFile` that
# `create_file` answers (its `write`, `set_mode` and `sync`).
#
# New in the Mojo port: each call of the port on its own, so that the port is covered as the
# Rust crate's tests cover it through a publish: `read_dir` (not `.` and `..`, a link refused),
# `exists` (a link is something, a path through a file is an error), the service lock (a second
# holder is refused at once, the first release lets the next in), `create_stage` (its name, mode
# and owner, two different stages), `create_file` (a fresh file at 0600, never over an existing one,
# the three calls of the file), `set_mode`, `sync_dir`, `rename` (replaces a file) and
# `remove_tree` (a read-only tree, a link not followed).
#
# Where the tests run as root, the assertions that need a user who is not root say so and stop.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import IoError, chmod, geteuid, join, list_names, lstat, mkdir, mkdir_p, read_text, symlink

from hostkeeper_install.fakes import VersionRig, me, mode_of, owner_of
from hostkeeper_install.version_fs import HostFs, Owner

comptime EAGAIN = 11


def _exists(path: String) raises -> Bool:
    return Bool(lstat(path))


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


# Proves the port takes plain paths and follows no link: the packages directory itself may not be a link or be absent; a
# path with `..`, an absolute one and an empty one are `InvalidInput`; a component that is a link is not followed (a stage
# and a file below it are refused and nothing is made through it); an absent tree is removed without error and a tree below
# an absent directory is an error; removing a link removes the link and not its target; `real_path` joins the root; and a packages
# directory that cannot be written refuses a new service. Catches the production port following a link or taking a path that is
# not plain.
def test_the_host_port_takes_plain_paths_and_follows_no_link() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_host")
    var link = join(rig.root, "link")
    symlink(rig.packages, link)
    var through = False
    try:
        _ = HostFs.open(link, me())
    except e:
        through = True
    assert_true(through, "a link as the packages directory")
    var absent = False
    try:
        _ = HostFs.open(join(rig.root, "absent"), me())
    except e:
        absent = e.kind == IoError.NOT_FOUND
    assert_true(absent)
    var host = rig.host()
    for bad in ["../x", "/abs", ""]:
        var kind = -1
        try:
            _ = host.create_file(String(bad))
        except e:
            kind = e.kind
        assert_equal(kind, IoError.INVALID_INPUT, "[" + String(bad) + "]")
    mkdir(join(rig.packages, "real"))
    symlink("real", join(rig.packages, "via"))
    var stage_failed = False
    try:
        _ = host.create_stage("via")
    except e:
        stage_failed = True
    assert_true(stage_failed)
    var file_failed = False
    try:
        _ = host.create_file("via/y")
    except e:
        file_failed = True
    assert_true(file_failed)
    assert_false(_exists(join(rig.packages, "real/y")))
    var below_absent = False
    try:
        host.remove_tree("nothing/here")
    except e:
        below_absent = True
    assert_true(below_absent)
    host.remove_tree("nothing")
    host.remove_tree("via")
    assert_true(_exists(join(rig.packages, "real")))
    assert_false(_exists(join(rig.packages, "via")))
    assert_equal(host.real_path("a/b"), join(rig.packages, "a/b"))

    if geteuid() == 0:
        print("skipped the refusal of a packages directory nobody may write: root writes it")
        return
    chmod(rig.packages, 0o555)
    var denied = -1
    try:
        host.create_service("new-service")
    except e:
        denied = e.kind
    assert_equal(denied, IoError.PERMISSION_DENIED)
    chmod(rig.packages, 0o755)
    _put(join(rig.packages, "afile"), "x")
    var file_stage = False
    try:
        _ = host.create_stage("afile")
    except e:
        file_stage = True
    assert_true(file_stage)


# Proves what the port creates is given to its owner: the owner `Owner.root()` is 0 and 0; a service the running user's port
# makes is that user's; and for a user who is not root, a port whose owner is root refuses the create (`PermissionDenied`)
# rather than leaving what it made owned by that user. Catches the production owner being anything but root, and a port that
# gives what it makes to no one.
def test_what_the_host_port_creates_is_given_to_its_owner() raises:
    assert_true(Owner.root() == Owner(0, 0))
    var rig = VersionRig.new(test_tmpdir(), "fmt_owner")
    var host = rig.host()
    host.create_service("mine")
    var owned = owner_of(join(rig.packages, "mine"))
    assert_equal(owned[0], me().uid)
    assert_equal(owned[1], me().gid)
    if me().uid == 0:
        print("skipped the refusal: these tests run as root")
        return
    var root = HostFs.open(rig.packages, Owner.root())
    var denied = -1
    try:
        root.create_service("roots")
    except e:
        denied = e.kind
    assert_equal(denied, IoError.PERMISSION_DENIED)


# New in the Mojo port. Proves `read_dir` lists the names of a directory and not `.` and `..`, an empty directory lists
# none, a link in place of the directory is refused, and a file is no directory. Catches a listing that follows a link.
def test_read_dir_lists_names_and_follows_no_link() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_read_dir")
    var host = rig.host()
    host.create_service("svc")
    assert_equal(len(host.read_dir("svc")), 0)
    _put(join(rig.packages, "svc/b"), "x")
    mkdir(join(rig.packages, "svc/a"))
    var names = host.read_dir("svc")
    assert_equal(len(names), 2)
    assert_true("a" in names)
    assert_true("b" in names)
    symlink("svc", join(rig.packages, "alias"))
    var through = False
    try:
        _ = host.read_dir("alias")
    except e:
        through = True
    assert_true(through)
    var of_file = False
    try:
        _ = host.read_dir("svc/b")
    except e:
        of_file = True
    assert_true(of_file)


# New in the Mojo port. Proves `exists` is true for a file, a directory and a link (a dangling one too, looked at and not
# followed), false for a name that is not there and for one below a directory that is not, and an error for a path through a
# file. Catches a dangling link taken for nothing, or a failed look taken for "not there".
def test_exists_looks_without_following_a_link() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_exists")
    var host = rig.host()
    _put(join(rig.packages, "f"), "x")
    mkdir(join(rig.packages, "d"))
    symlink("nowhere", join(rig.packages, "dangling"))
    assert_true(host.exists("f"))
    assert_true(host.exists("d"))
    assert_true(host.exists("dangling"))
    assert_false(host.exists("none"))
    assert_false(host.exists("none/below"))
    var through = False
    try:
        _ = host.exists("f/below")
    except e:
        through = e.kind == IoError.NOT_A_DIRECTORY
    assert_true(through)


# New in the Mojo port. Proves the lock of a service is exclusive and not waited for: a second holder is refused at once
# (the error of a lock that would block, EAGAIN), the lock is the directory's own so another service's is free, and it is
# released when its holder is dropped. Catches a lock that waits, or one that outlives its holder.
def test_the_service_lock_is_exclusive_and_released_with_its_holder() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_lock")
    var host = rig.host()
    host.create_service("a")
    host.create_service("b")
    var first = host.lock("a")
    var errno = -1
    try:
        _ = rig.host().lock("a")
    except e:
        errno = e.errno
    assert_equal(errno, EAGAIN)
    var other = host.lock("b")
    _ = other^
    _ = first^
    var again = host.lock("a")
    _ = again^
    var not_a_dir = False
    try:
        _ = host.lock("missing")
    except e:
        not_a_dir = e.kind == IoError.NOT_FOUND
    assert_true(not_a_dir)


# New in the Mojo port. Proves `create_stage` makes an empty directory `.stage-` and sixteen hex digits at mode 0700, owned by the
# port's owner, in the service directory, answers its path relative to the packages directory, and makes a different one each time.
# Catches a stage name that is reused, or open to other users.
def test_create_stage_makes_a_private_directory_with_a_new_name() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_stage")
    var host = rig.host()
    host.create_service("svc")
    var one = host.create_stage("svc")
    var two = host.create_stage("svc")
    assert_true(one != two)
    for stage in [one, two]:
        assert_true(stage.startswith("svc/.stage-"), stage)
        assert_equal(stage.byte_length(), "svc/.stage-".byte_length() + 16, stage)
        var real = host.real_path(stage)
        assert_equal(mode_of(real), 0o700)
        assert_equal(len(list_names(real)), 0)
        assert_equal(owner_of(real)[0], me().uid)
    var missing = False
    try:
        _ = host.create_stage("absent")
    except e:
        missing = e.kind == IoError.NOT_FOUND
    assert_true(missing)


# New in the Mojo port. Proves `create_file` makes a new empty file at 0600 for its owner, the file takes its bytes, a mode and a
# sync, the file is never made over one that is there (`AlreadyExists`) nor through a link at its end, and the bytes of a second write
# follow the first. Catches a seal written over another file, or through a link.
def test_create_file_makes_a_new_file_and_never_over_another() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_file")
    var host = rig.host()
    host.create_service("svc")
    var file = host.create_file("svc/.seal.tmp")
    var real = host.real_path("svc/.seal.tmp")
    assert_equal(mode_of(real), 0o600)
    assert_equal(owner_of(real)[0], me().uid)
    var first = String('{"a"')
    var second = String(":1}")
    file.write(first.as_bytes())
    file.write(second.as_bytes())
    file.set_mode(0o400)
    file.sync()
    assert_equal(read_text(real), '{"a":1}')
    assert_equal(mode_of(real), 0o400)
    var again = -1
    try:
        _ = host.create_file("svc/.seal.tmp")
    except e:
        again = e.kind
    assert_equal(again, IoError.ALREADY_EXISTS)
    symlink("elsewhere", join(rig.packages, "svc/linked"))
    var through = False
    try:
        _ = host.create_file("svc/linked")
    except e:
        through = True
    assert_true(through)
    assert_false(_exists(join(rig.packages, "svc/elsewhere")))


# New in the Mojo port. Proves `set_mode` sets the permission bits of a directory and a file, refuses a link at the end of the path, and
# says so for a path that is not there; `sync_dir` makes a directory durable and refuses a file. Catches a mode set through a link.
def test_set_mode_and_sync_dir_take_what_they_name_and_follow_no_link() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_mode")
    var host = rig.host()
    mkdir(join(rig.packages, "d"))
    _put(join(rig.packages, "f"), "x")
    symlink("d", join(rig.packages, "l"))
    host.set_mode("d", 0o711)
    host.set_mode("f", 0o400)
    assert_equal(mode_of(join(rig.packages, "d")), 0o711)
    assert_equal(mode_of(join(rig.packages, "f")), 0o400)
    var through = False
    try:
        host.set_mode("l", 0o700)
    except e:
        through = True
    assert_true(through)
    var absent = False
    try:
        host.set_mode("none", 0o700)
    except e:
        absent = e.kind == IoError.NOT_FOUND
    assert_true(absent)
    host.sync_dir("d")
    var of_file = False
    try:
        host.sync_dir("f")
    except e:
        of_file = True
    assert_true(of_file)


# New in the Mojo port. Proves `rename` moves a directory to a new name, replaces a file at the new name, and is an error when the old name is not
# there. Catches a rename that refuses to replace the temporary seal's target.
def test_rename_moves_a_directory_and_replaces_a_file() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_rename")
    var host = rig.host()
    mkdir(join(rig.packages, "from"))
    host.rename("from", "to")
    assert_false(_exists(join(rig.packages, "from")))
    assert_true(_exists(join(rig.packages, "to")))
    _put(join(rig.packages, "new"), "new")
    _put(join(rig.packages, "old"), "old")
    host.rename("new", "old")
    assert_equal(read_text(join(rig.packages, "old")), "new")
    var absent = False
    try:
        host.rename("none", "other")
    except e:
        absent = e.kind == IoError.NOT_FOUND
    assert_true(absent)


# New in the Mojo port. Proves `remove_tree` removes a tree whose directories are read-only (0555) and a lone file, and does not follow a link in it: the
# link goes, the directory it names and what is in it stay. Catches a removal that stops at a read-only directory, or deletes through a link.
def test_remove_tree_removes_a_read_only_tree_and_follows_no_link() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_remove")
    var host = rig.host()
    mkdir_p(join(rig.packages, "keep"))
    _put(join(rig.packages, "keep/precious"), "p")
    mkdir_p(join(rig.packages, "t/a/b"))
    _put(join(rig.packages, "t/a/b/f"), "x")
    symlink(join(rig.packages, "keep"), join(rig.packages, "t/link"))
    chmod(join(rig.packages, "t/a/b"), 0o555)
    chmod(join(rig.packages, "t/a"), 0o555)
    chmod(join(rig.packages, "t"), 0o555)
    host.remove_tree("t")
    assert_false(_exists(join(rig.packages, "t")))
    assert_true(_exists(join(rig.packages, "keep/precious")))
    _put(join(rig.packages, "lone"), "x")
    host.remove_tree("lone")
    assert_false(_exists(join(rig.packages, "lone")))


# New in the Mojo port. Proves `create_service` makes the directory when it is missing, gives it to the owner at mode 0711, does the same on
# a directory that is there (so a call stopped half-way is finished by the next), refuses a file or a link in its place, and a name that is not plain.
# Catches a service directory left 0700 or 0755, or a link followed.
def test_create_service_makes_or_repairs_the_directory_and_follows_no_link() raises:
    var rig = VersionRig.new(test_tmpdir(), "fmt_service")
    var host = rig.host()
    host.create_service("svc")
    assert_equal(mode_of(join(rig.packages, "svc")), 0o711)
    chmod(join(rig.packages, "svc"), 0o700)
    host.create_service("svc")
    assert_equal(mode_of(join(rig.packages, "svc")), 0o711)
    _put(join(rig.packages, "afile"), "x")
    var file_failed = False
    try:
        host.create_service("afile")
    except e:
        file_failed = True
    assert_true(file_failed)
    symlink("svc", join(rig.packages, "alias"))
    var link_failed = False
    try:
        host.create_service("alias")
    except e:
        link_failed = True
    assert_true(link_failed)
    var plain = -1
    try:
        host.create_service("a/b/..")
    except e:
        plain = e.kind
    assert_equal(plain, IoError.INVALID_INPUT)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
