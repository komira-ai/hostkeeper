# =============================================================================
# test_serve_repositories.mojo -- `--repositories` (packages-repositories.md sections 3.1 and 3.2): the directory is judged at
# the start by the daemon's own loader, as it will be at `/etc/hostkeeper/repositories/`, and its files reach every seed byte
# for byte.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/repositories.rs (an_accepted_directory_reaches_the_seed_byte_for_byte,
# each_loader_refusal_refuses_the_start_naming_the_file, a_missing_or_empty_directory_refuses_the_start,
# a_keyring_too_large_armored_or_with_an_unusable_name_is_refused).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe.testing import bytes_of
from hostkeeper_pxe_seed.inputs import DaemonConfigText, InstallDisk, RepositoryFile, RepositoryFiles
from hostkeeper_pxe_seed.kernel import KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.menu import MenuRequest, Mode
from hostkeeper_pxe_seed.partitions import ExtraPartitions
from hostkeeper_pxe_seed.rig import AlwaysIn, record as seed_record
from hostkeeper_pxe_seed.seed import DebSource, SeedInputs, seed
from hostkeeper_steps._sys import chmod, join, mkdir, read_text, remove_tree, symlink, unlink
from hostkeeper_pxe._sys import write_bytes

from hostkeeper_pxe.serve_kit import (
    local_server,
    DAEMON_CONFIG,
    RECORDED,
    Client,
    Kit,
    Running,
    http,
    refused,
    tftp_read,
    with_flag,
)

comptime KEYRING_BYTES = 6


def keyring() -> List[UInt8]:
    """A keyring's bytes: not text, with a zero and a high byte."""
    var out = List[UInt8]()
    out.append(0x99)
    out.append(0x01)
    out.append(0x0D)
    out.append(0x00)
    out.append(0xFF)
    out.append(0x0A)
    return out^


def stanza(keyring_name: String) -> String:
    """The stanza of an entry whose keyring is `keyring_name`, as the host will see it."""
    return String(
        "Types: deb\nURIs: https://packages.example.com/apt\nSuites: testing\nComponents: main\n",
        "Signed-By: /etc/hostkeeper/repositories/",
        keyring_name,
        "\n",
    )


def put(dir: String, name: String, bytes: List[UInt8], mode: Int) raises:
    var path = join(dir, name)
    write_bytes(path, bytes)
    chmod(path, mode)


def directory(kit: Kit) raises -> String:
    """A directory `repositories` in the kit's scratch directory (mode 0755) holding the entry `a.sources` and its keyring
    `k.gpg`."""
    var dir = join(kit.root, "repositories")
    mkdir(dir)
    chmod(dir, 0o755)
    put(dir, "a.sources", bytes_of(stanza("k.gpg")), 0o644)
    put(dir, "k.gpg", keyring(), 0o644)
    return dir


def args(kit: Kit, dir: String) raises -> List[String]:
    """The command line of a proxy run of `kit` with `--repositories dir`."""
    var extra = List[String]()
    extra.append("--repositories")
    extra.append(dir)
    return kit.args("proxy", Client().local(), extra)


def refusal(kit: Kit, dir: String) raises -> String:
    """The start refused with `dir`: its error, once no line was logged."""
    var end = refused(args(kit, dir))
    assert_equal(len(end.lines), 0, String(end.lines.__len__(), " lines were logged"))
    assert_false(end.ok(), "the start was not refused")
    return end.why()


def text_of(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def test_an_accepted_directory_reaches_the_seed_byte_for_byte() raises:
    """Proves that a run with an accepted directory serves, to the recorded MAC, the user-data the generator makes from the
    same files: the `.sources` text and the keyring (not text) are in its `write_files`, byte for byte, in name order, before
    the daemon config's. Catches a run that checks the directory and then installs hosts without their repository entries, or
    with a keyring altered on the way."""
    var kit = Kit("repositories-served")
    var dir = directory(kit)
    var run = Running(args(kit, dir))
    var menu = tftp_read(run.tftp, String("/grub/hostkeeper/x86_64/", RECORDED))
    assert_true(menu.ok)
    _ = run.wait("install linux-x86_64 as host new-1")
    var user = http(run.http, "GET", String("/seed/", RECORDED, "/user-data"))
    assert_equal(user.status, 200)
    var stated = seed_record("new-1", None, None)
    var request = MenuRequest.parse(String("grub/hostkeeper/x86_64/", RECORDED))
    var answers = AlwaysIn(stated)
    var choice = request.value().choose(Mode.PROXY, answers)
    assert_true(choice.is_install())
    var install = choice.install.take()
    var server = local_server(Int(run.http.port))
    var listed = List[RepositoryFile]()
    listed.append(RepositoryFile("k.gpg", keyring()))
    listed.append(RepositoryFile("a.sources", bytes_of(stanza("k.gpg"))))
    var files = RepositoryFiles.new(listed)
    var want = seed(
        SeedInputs(
            install,
            server,
            DebSource.BOOT_SERVER,
            DaemonConfigText.parse(DAEMON_CONFIG),
            AuthorizedKeys.parse(read_text(kit.keys)),
            InstallDisk(),
            None,
            Optional[RepositoryFiles](files.copy()),
            ExtraPartitions(),
            KernelParameters(),
        )
    )
    var served = text_of(user.body)
    assert_equal(served, want.user_data)
    var sources_at = served.find("repositories/a.sources").or_else(-1)
    var keyring_at = served.find("repositories/k.gpg").or_else(-1)
    var config_at = served.find("hostkeeper.toml").or_else(-1)
    assert_true(sources_at >= 0 and keyring_at >= 0 and config_at >= 0, served)
    assert_true(sources_at < keyring_at and keyring_at < config_at, served)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def test_each_loader_refusal_refuses_the_start_naming_the_file() raises:
    """Proves that each defect the daemon's loader refuses is refused at the start, naming the file in the operator's
    directory and the loader's reason, before a line is logged or a socket served: a key that turns off a check, a `Signed-By`
    naming the operator's own directory, a stray file, a name outside the grammar, a file others may write, a keyring that is
    a link. Catches a seed that installs hosts the daemon then refuses to start on, and an entry that weakens apt's checks on
    every machine."""
    var kit = Kit("repositories-refused")
    var dir = directory(kit)

    var weak = String(stanza("k.gpg"), "Trusted: yes\n")
    put(dir, "a.sources", bytes_of(weak), 0o644)
    assert_equal(
        refusal(kit, dir),
        String(join(dir, "a.sources"), ": has the key \"trusted\", which turns off a check of apt's"),
    )

    var own = stanza("k.gpg").replace("/etc/hostkeeper/repositories", dir)
    put(dir, "a.sources", bytes_of(own), 0o644)
    assert_equal(
        refusal(kit, dir),
        String(
            join(dir, "a.sources"),
            ": has the Signed-By \"",
            join(dir, "k.gpg"),
            "\", not an absolute path of a keyring in its directory",
        ),
    )

    put(dir, "a.sources", bytes_of(stanza("k.gpg")), 0o644)
    put(dir, "notes.txt", bytes_of("x"), 0o644)
    assert_equal(
        refusal(kit, dir),
        String(join(dir, "notes.txt"), ": neither a .sources file nor a keyring one names"),
    )
    unlink(join(dir, "notes.txt"))

    put(dir, "Bad_Name.sources", bytes_of(stanza("k.gpg")), 0o644)
    assert_equal(
        refusal(kit, dir),
        String(join(dir, "Bad_Name.sources"), ": the name \"Bad_Name\" is not 1 to 32 bytes of [a-z0-9-]"),
    )
    unlink(join(dir, "Bad_Name.sources"))

    put(dir, "a.sources", bytes_of(stanza("k.gpg")), 0o666)
    assert_equal(
        refusal(kit, dir),
        String(join(dir, "a.sources"), ": has mode 0666: group or others can write it"),
    )
    put(dir, "a.sources", bytes_of(stanza("k.gpg")), 0o644)

    unlink(join(dir, "k.gpg"))
    put(kit.root, "real.gpg", keyring(), 0o644)
    symlink(join(kit.root, "real.gpg"), join(dir, "k.gpg"))
    assert_equal(
        refusal(kit, dir),
        String(join(dir, "a.sources"), ": the keyring it names is a symbolic link"),
    )
    kit.alive()


def test_a_missing_or_empty_directory_refuses_the_start() raises:
    """Proves that a directory that is missing, one holding no file, and one that is a file are refused naming the
    directory: the flag names nothing an install could use. Catches a run that serves seeds with no repository after the
    operator asked for some."""
    var kit = Kit("repositories-none")
    var dir = join(kit.root, "repositories")
    var none = String(dir, ": the directory is missing or holds no repository entry (a .sources file)")
    assert_equal(refusal(kit, dir), none)
    mkdir(dir)
    chmod(dir, 0o755)
    assert_equal(refusal(kit, dir), none)
    remove_tree(dir)
    put(kit.root, "repositories", bytes_of("x"), 0o644)
    assert_equal(refusal(kit, dir), String(dir, ": is not a directory"))
    kit.alive()


def test_a_keyring_too_large_armored_or_with_an_unusable_name_is_refused() raises:
    """Proves that a keyring over 1 MiB or armored is refused by the loader naming the entry, that one of exactly 1 MiB is
    accepted, and that a keyring whose name a seed cannot carry is refused naming the directory. Catches a multi-megabyte file
    copied into the seed of every machine, an armored keyring sent to every machine whose apt cannot read it, and a
    `write_files` path built from a name with a space in it."""
    var kit = Kit("repositories-keyring")
    var dir = directory(kit)
    var full = keyring()
    while len(full) < 1024 * 1024 + 1:
        full.append(0)
    put(dir, "k.gpg", full, 0o644)
    assert_equal(
        refusal(kit, dir),
        String(join(dir, "a.sources"), ": the keyring it names is over 1048576 bytes"),
    )
    put(dir, "k.gpg", bytes_of("-----BEGIN PGP PUBLIC KEY BLOCK-----\n"), 0o644)
    assert_equal(
        refusal(kit, dir),
        String(
            join(dir, "a.sources"),
            ": the keyring it names is not a binary OpenPGP keyring (it is empty or armored text); apt reads armor only"
            " from a keyring named .asc",
        ),
    )
    _ = full.pop()
    put(dir, "k.gpg", full, 0o644)
    var run = Running(args(kit, dir))
    var end = run^.stop()
    assert_true(end.ok(), "a keyring of exactly 1 MiB is accepted")
    unlink(join(dir, "k.gpg"))
    put(dir, "my key.gpg", keyring(), 0o644)
    put(dir, "a.sources", bytes_of(stanza("my key.gpg")), 0o644)
    assert_equal(
        refusal(kit, dir),
        String(
            dir,
            ": the repository file name \"my key.gpg\" is not 1 to 255 of A-Za-z0-9._+-, not starting with a dot",
        ),
    )
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
