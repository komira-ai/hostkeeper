# =============================================================================
# test_repo_config_keyring.mojo -- the keyring an entry names (packages-repositories.md
# section 3.1): read once, up to MAX_KEYRING_BYTES, refused when it is not a binary OpenPGP
# keyring (empty or armored text), and `load_with_keyrings` gives the bytes it judged.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/repositories_keyring.rs (all four tests, under the
# same names). The Rust `BTreeMap<PathBuf, Vec<u8>>` of `Loaded.keyrings` is a `List[KeyringFile]`
# in the order of the paths (`KeyringFile.path`, `KeyringFile.bytes`).
#
# New in the Mojo port: a keyring of one byte, a keyring named `.asc` that is a prefix of the
# armor header, and a keyring that two entries share is read once.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import chmod, geteuid, join, mkdir, read_file, write_private
from hostkeeper_steps.fakes import scratch

from hostkeeper_install.repository_config import (
    MAX_KEYRING_BYTES,
    FileFault,
    RepositoriesError,
    load,
    load_as,
    load_with_keyrings,
)

comptime PLACED = "/etc/hostkeeper/repositories"


def _keyring() -> List[UInt8]:
    """A binary keyring's first bytes: an OpenPGP public-key packet header, then a zero and a high byte."""
    var out = List[UInt8]()
    out.append(0x99)
    out.append(0x01)
    out.append(0x0D)
    out.append(0x04)
    out.append(0x00)
    out.append(0xFF)
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _armored() -> List[UInt8]:
    """The first line of an armored keyring, which apt does not take from a `.gpg` path."""
    return _bytes("-----BEGIN PGP PUBLIC KEY BLOCK-----\n\nmQENBF\n")


def _me() -> UInt32:
    return geteuid()


def _put(dir: String, name: String, bytes: List[UInt8]) raises -> String:
    var path = join(dir, name)
    write_private(path, Span(bytes))
    chmod(path, 0o644)
    return path^


def _dir_with(name: String, signed_dir: String, keyring: List[UInt8]) raises -> String:
    """A directory (mode 0755) holding `a.sources`, whose `Signed-By` is `<signed_dir>/k.gpg`, and the keyring `k.gpg` holding `keyring`."""
    var dir = join(scratch(test_tmpdir(), "cfg_keyring_" + name), "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    var shown = signed_dir.replace("@DIR@", dir)
    _ = _put(
        dir,
        "a.sources",
        _bytes(
            "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\nSigned-By: "
            + shown
            + "/k.gpg\n"
        ),
    )
    _ = _put(dir, "k.gpg", keyring)
    return dir^


def _refused(dir: String) raises -> RepositoriesError:
    try:
        _ = load(dir, _me())
    except e:
        return e.copy()
    raise Error("the start was not refused")


def _not_binary(path: String) -> RepositoriesError:
    return RepositoriesError.keyring(path, FileFault.not_binary_keyring())


# Proves an armored keyring, an empty one and a text file are refused, naming the entry, with
# the text that says apt takes a binary keyring, by `load` and by `load_as` alike.
# Catches a start that accepts a keyring apt cannot read, so every `apt-get update` of the
# entry fails with no public key.
def test_a_keyring_that_is_armored_empty_or_text_is_refused_naming_the_entry() raises:
    var bodies = List[List[UInt8]]()
    bodies.append(_armored())
    bodies.append(List[UInt8]())
    bodies.append(_bytes("keyring"))
    for index in range(len(bodies)):
        var dir = _dir_with("text_" + String(index), "@DIR@", bodies[index].copy())
        var sources = join(dir, "a.sources")
        var error = _refused(dir)
        assert_true(error == _not_binary(sources))
        assert_equal(
            String(error),
            sources
            + ": the keyring it names is not a binary OpenPGP keyring (it is empty or armored text); apt reads"
            " armor only from a keyring named .asc",
        )
        var placed = _dir_with("text_p_" + String(index), PLACED, bodies[index].copy())
        var as_placed = False
        try:
            _ = load_as(placed, PLACED, _me())
        except e:
            as_placed = e == _not_binary(join(placed, "a.sources"))
        assert_true(as_placed)


# Proves the keyring's bound: one of exactly `MAX_KEYRING_BYTES` loads, one byte more is
# refused naming the entry and the bound.
# Catches an unbounded read of a file the operator mistook for a keyring, or a bound that
# refuses a keyring of its full size.
def test_a_keyring_loads_up_to_the_bound_and_is_refused_over_it() raises:
    assert_equal(MAX_KEYRING_BYTES, 1024 * 1024)
    var bytes = _keyring()
    while len(bytes) < MAX_KEYRING_BYTES:
        bytes.append(0x2A)
    var dir = _dir_with("full", "@DIR@", bytes.copy())
    assert_equal(len(load(dir, _me()).names()), 1)
    bytes.append(0x2A)
    _ = _put(dir, "k.gpg", bytes)
    var error = _refused(dir)
    assert_equal(String(error), join(dir, "a.sources") + ": the keyring it names is over 1048576 bytes")


# Proves `load_with_keyrings` gives the entries `load_as` gives and the bytes of each keyring,
# by the path the entries name it by (under the placed path); two entries sharing one keyring
# give it once. A missing directory gives no entry and no keyring.
# Catches keyring bytes other than those judged, or keyed by the staging path.
def test_load_with_keyrings_gives_each_keyrings_bytes_by_its_placed_path() raises:
    var dir = _dir_with("digest", PLACED, _keyring())
    var text = read_file(join(dir, "a.sources"))
    _ = _put(dir, "b.sources", text)
    var loaded = load_with_keyrings(dir, PLACED, _me())
    assert_true(loaded.repositories == load_as(dir, PLACED, _me()))
    var names = loaded.repositories.names()
    assert_equal(len(names), 2)
    assert_equal(names[0], "a")
    assert_equal(names[1], "b")
    assert_equal(len(loaded.keyrings), 1)
    assert_equal(loaded.keyrings[0].path, PLACED + "/k.gpg")
    assert_true(loaded.keyrings[0].bytes == _keyring())
    var none = load_with_keyrings(join(dir, "none"), PLACED, _me())
    assert_true(none.repositories.is_empty())
    assert_equal(len(none.keyrings), 0)


# Proves a keyring named `.asc` is judged as apt reads it, as armor: an armored one loads, and
# a binary one or an empty one is refused naming the entry; the armored text that loads at
# `.asc` is refused at `.gpg` (the first test).
# Catches a host whose working `.asc` keyring stops its daemon, or a `.asc` file apt cannot
# read accepted.
def test_a_keyring_named_asc_must_be_armored() raises:
    var dir = join(scratch(test_tmpdir(), "cfg_keyring_asc"), "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    var sources = _put(
        dir,
        "a.sources",
        _bytes(
            "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\nSigned-By: "
            + dir
            + "/k.asc\n"
        ),
    )
    _ = _put(dir, "k.asc", _armored())
    var loaded = load_with_keyrings(dir, dir, _me())
    assert_equal(len(loaded.keyrings), 1)
    assert_equal(loaded.keyrings[0].path, join(dir, "k.asc"))
    assert_true(loaded.keyrings[0].bytes == _armored())
    var bodies = List[List[UInt8]]()
    bodies.append(_keyring())
    bodies.append(List[UInt8]())
    for i in range(len(bodies)):
        _ = _put(dir, "k.asc", bodies[i].copy())
        var error = _refused(dir)
        assert_true(error == RepositoriesError.keyring(sources, FileFault.not_armored_keyring()))
        assert_equal(
            String(error),
            sources
            + ': the keyring it names is named .asc but does not begin "-----BEGIN PGP PUBLIC KEY BLOCK-----";'
            " apt reads a .asc keyring as armor",
        )


# New in the Mojo port. Proves a binary keyring of one byte whose high bit is set loads, one
# whose high bit is clear is refused, and a `.asc` keyring that is only the start of the armor
# header is refused. Catches a test of the first byte that reads the wrong bit, and a prefix
# check that stops at the first byte.
def test_the_first_byte_and_the_armor_header_decide_the_kind_of_a_keyring() raises:
    var one = List[UInt8]()
    one.append(0x80)
    var dir = _dir_with("one_byte", "@DIR@", one^)
    assert_equal(len(load(dir, _me()).names()), 1)
    var low = List[UInt8]()
    low.append(0x7F)
    _ = _put(dir, "k.gpg", low^)
    assert_true(_refused(dir) == _not_binary(join(dir, "a.sources")))
    var asc = join(scratch(test_tmpdir(), "cfg_keyring_prefix"), "repositories")
    mkdir(asc)
    chmod(asc, 0o755)
    var sources = _put(
        asc,
        "a.sources",
        _bytes(
            "Types: deb\nURIs: https://repo.example.com/debian\nSuites: stable\nComponents: main\nSigned-By: "
            + asc
            + "/k.asc\n"
        ),
    )
    _ = _put(asc, "k.asc", _bytes("-----BEGIN PGP"))
    assert_true(_refused(asc) == RepositoriesError.keyring(sources, FileFault.not_armored_keyring()))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
