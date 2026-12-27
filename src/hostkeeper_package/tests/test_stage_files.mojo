# =============================================================================
# test_stage_files.mojo -- the staging file and the directory it is made in: names, exclusive creation, the service
# directory, and the sweep of orphans.
# =============================================================================
#
# The port of the file half of crates/hostkeeper-package/src/stage_tests.rs, with the same names:
# the_staging_file_is_never_created_through_an_existing_path, staging_names_have_the_prefix_and_never_repeat,
# the_service_directory_is_made_or_must_be_a_real_directory, an_orphan_fetch_file_is_removed_and_only_that,
# a_service_directory_that_is_a_link_or_open_is_not_swept and a_service_directory_writable_by_group_or_others_is_refused.
# The download half is test_stage_download.mojo.
#
# A Rust value that is removed when it is dropped (`TempFile`) is removed here when it is destroyed, and a test that means
# the drop says so with `_ = value^`.
#
# New in the Mojo port: the constants of the module (`PREFIX`, `SERVICE_DIR_MODE`, `NAME_TRIES`) and a name list that is
# empty.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName
from hostkeeper_package.fakes import assert_strings, bytes_of, service_dir
from hostkeeper_package.stage import (
    NAME_TRIES,
    PREFIX,
    PlainWriter,
    SERVICE_DIR_MODE,
    create,
    is_dir,
    make_dir,
    names,
    remove_orphan_fetches,
)
from hostkeeper_package._sys import (
    IoError,
    chmod,
    join,
    list_names,
    lstat,
    mkdir,
    mkdir_p,
    read_text,
    symlink,
    write_atomic,
)
from hostkeeper_steps.fakes import scratch


def _mode(path: String) raises -> Int:
    """The permission bits of `path`."""
    return lstat(path).value().mode & 0o7777


def _put(dir: String, name: String, text: String) raises:
    var bytes = bytes_of(text)
    write_atomic(dir, name, Span(bytes))


def _strings(*items: String) -> List[String]:
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def _service(name: String) raises -> ServiceName:
    return ServiceName.parse(name)


def _create_refusal(dir: String, tried: List[String]) raises -> IoError:
    """What `create` is refused with; raises when it creates."""
    try:
        _ = create(dir, tried)
    except e:
        return e.copy()
    raise Error("taken: a staging file was made in " + dir)


def _is_dir_refusal(dir: String) raises -> IoError:
    try:
        _ = is_dir(dir)
    except e:
        return e.copy()
    raise Error("taken: is_dir accepted " + dir)


def _make_dir_refusal(dir: String) raises -> IoError:
    try:
        make_dir(dir)
    except e:
        return e.copy()
    raise Error("taken: make_dir accepted " + dir)


def _sweep_refusal(root: String, service: String) raises -> IoError:
    var name = _service(service)
    try:
        remove_orphan_fetches(root, name)
    except e:
        return e.copy()
    raise Error("taken: the sweep of " + service + " was done")


# Proves a staging file is never opened through a name that exists: a link at the first name is skipped, its target is not
# touched, and the file is made under the next name, mode 0600; when every name exists nothing is opened and the error is
# `AlreadyExists`; a directory that is missing is its own error; and the file is removed when its value is destroyed.
# Catches a staging file written through a link that sits at its name.
def test_the_staging_file_is_never_created_through_an_existing_path() raises:
    var dir = scratch(test_tmpdir(), "stage_exclusive")
    var svc = join(dir, "svc")
    mkdir(svc)
    var outside = join(dir, "outside")
    _put(dir, "outside", "keep")
    symlink(outside, join(svc, ".fetch-taken"))

    var tried = _strings(".fetch-taken", ".fetch-free")
    var made = create(svc, tried)
    assert_equal(made.temp.path(), join(svc, ".fetch-free"))
    made.file.write_all(bytes_of("new"))
    assert_equal(read_text(outside), "keep")
    assert_equal(_mode(made.temp.path()), 0o600)

    var refused = _create_refusal(svc, tried)
    assert_equal(refused.kind, IoError.ALREADY_EXISTS)
    assert_equal(read_text(outside), "keep")
    assert_equal(read_text(join(svc, ".fetch-free")), "new")

    var missing = _create_refusal(join(dir, "absent"), _strings("x"))
    assert_equal(missing.kind, IoError.NOT_FOUND)

    _ = made^
    assert_strings(list_names(svc), _strings(".fetch-taken"))


# Proves the plain writer writes the bytes it is given to the staging file, in order, and the file holds them when the
# value is destroyed last. Catches a writer that drops or reorders bytes.
def test_the_plain_writer_writes_to_the_staging_file() raises:
    var dir = scratch(test_tmpdir(), "stage_plain")
    var made = create(dir, _strings(".fetch-plain"))
    var writer = PlainWriter()
    writer.write_all(made.file, bytes_of("ab"))
    writer.write_all(made.file, bytes_of("cd"))
    writer.write_all(made.file, List[UInt8]())
    assert_equal(read_text(made.temp.path()), "abcd")
    _ = made^
    assert_equal(len(list_names(dir)), 0)


# Proves a list of no names is `AlreadyExists` and opens nothing. Catches a loop that falls off its end with some other
# error.
def test_no_name_to_try_is_already_exists() raises:
    var dir = scratch(test_tmpdir(), "stage_no_names")
    var refused = _create_refusal(dir, List[String]())
    assert_equal(refused.kind, IoError.ALREADY_EXISTS)
    assert_equal(len(list_names(dir)), 0)


# Proves each staging name has the prefix the orphan sweep looks for, the list has the 16 names of one try, and no two are
# alike across two lists. Catches two staging files of one process sharing a name.
def test_staging_names_have_the_prefix_and_never_repeat() raises:
    var first = names()
    var second = names()
    assert_equal(len(first), 16)
    assert_equal(NAME_TRIES, 16)
    var all = first.copy()
    all.extend(second^)
    assert_equal(len(all), 32)
    for i in range(len(all)):
        assert_true(all[i].startswith(".fetch-"), all[i])
        for j in range(i + 1, len(all)):
            assert_true(all[i] != all[j], all[i])
    assert_equal(PREFIX, ".fetch-")


# Proves `make_dir` makes a missing directory mode 0711 (whatever the umask), accepts an existing one as it is, and refuses
# a link to a directory, a file, and a path under a file; a missing parent is its own error. Catches a service directory
# that is a link (or not a directory) being written through, a missing one not being made, or one made that a service's
# user cannot pass through.
def test_the_service_directory_is_made_or_must_be_a_real_directory() raises:
    var dir = scratch(test_tmpdir(), "stage_dir")
    var svc = join(dir, "svc")
    assert_false(is_dir(svc))
    make_dir(svc)
    assert_true(is_dir(svc))
    assert_equal(_mode(svc), 0o711)
    assert_equal(SERVICE_DIR_MODE, 0o711)
    chmod(svc, 0o700)
    make_dir(svc)
    assert_equal(_mode(svc), 0o700)

    var link = join(dir, "link")
    symlink(svc, link)
    assert_equal(String(_make_dir_refusal(link)), link + " is not a directory")

    var file = join(dir, "file")
    _put(dir, "file", "x")
    assert_equal(String(_is_dir_refusal(file)), file + " is not a directory")
    assert_equal(_is_dir_refusal(join(file, "x")).kind, IoError.NOT_A_DIRECTORY)
    assert_equal(_make_dir_refusal(join(dir, "a/b")).kind, IoError.NOT_FOUND)


# Proves the sweep removes the service's `.fetch-*` files and links (the link's target stays) and nothing else: a
# `.fetch-*` directory, a `.stage-*` directory, a version directory, `current` and another service's `.fetch-*` stay; a
# service with no directory has nothing to remove. Catches an orphan sweep that is too wide, too narrow, or follows a link.
def test_an_orphan_fetch_file_is_removed_and_only_that() raises:
    var root = scratch(test_tmpdir(), "stage_orphans")
    var dir = join(root, "tierstore")
    var other = join(root, "other")
    service_dir(dir)
    mkdir_p(other)
    mkdir_p(join(dir, ".stage-1"))
    mkdir_p(join(dir, "1.4.2"))
    mkdir_p(join(dir, ".fetch-dir"))
    var outside = join(root, "outside")
    _put(root, "outside", "keep")
    _put(dir, ".fetch-1-0", "partial")
    _put(dir, ".fetch-1-2.json", "{}")
    symlink(outside, join(dir, ".fetch-x"))
    symlink("1.4.2", join(dir, "current"))
    _put(other, ".fetch-9-9", "theirs")

    remove_orphan_fetches(root, _service("tierstore"))
    assert_strings(list_names(dir), _strings(".fetch-dir", ".stage-1", "1.4.2", "current"))
    assert_equal(read_text(outside), "keep")
    assert_strings(list_names(other), _strings(".fetch-9-9"))

    remove_orphan_fetches(root, _service("absent"))


# Proves a service directory that is a link, or one others can write, is refused by the sweep with an error naming it, and
# the link's target is not touched. Catches a service directory that is a link being swept, or one others can write being
# used for a sweep.
def test_a_service_directory_that_is_a_link_or_open_is_not_swept() raises:
    var dir = scratch(test_tmpdir(), "stage_swept_linked")
    var elsewhere = join(dir, "elsewhere")
    mkdir(elsewhere)
    _put(elsewhere, ".fetch-1-1", "keep")
    symlink(elsewhere, join(dir, "tierstore"))
    assert_equal(String(_sweep_refusal(dir, "tierstore")), join(dir, "tierstore") + " is not a directory")
    assert_strings(list_names(elsewhere), _strings(".fetch-1-1"))

    var open = join(dir, "open")
    service_dir(open)
    chmod(open, 0o777)
    assert_equal(String(_sweep_refusal(dir, "open")), open + " is writable by group or others")
    chmod(open, 0o755)


# Proves a directory writable by its group, by others, or by both is refused by `is_dir` and `make_dir` with the error
# naming it, and 0755, 0700 and 0555 are accepted. Catches a service directory that other accounts can write to being used.
def test_a_service_directory_writable_by_group_or_others_is_refused() raises:
    var dir = scratch(test_tmpdir(), "stage_writable")
    var svc = join(dir, "svc")
    service_dir(svc)
    var refused = List[Int]()
    refused.append(0o775)
    refused.append(0o757)
    refused.append(0o777)
    refused.append(0o722)
    var expected = svc + " is writable by group or others"
    for i in range(len(refused)):
        chmod(svc, refused[i])
        assert_equal(String(_is_dir_refusal(svc)), expected, String(refused[i]))
        assert_equal(String(_make_dir_refusal(svc)), expected, String(refused[i]))
    var accepted = List[Int]()
    accepted.append(0o755)
    accepted.append(0o700)
    accepted.append(0o555)
    for i in range(len(accepted)):
        chmod(svc, accepted[i])
        assert_true(is_dir(svc), String(accepted[i]))
    chmod(svc, 0o755)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
