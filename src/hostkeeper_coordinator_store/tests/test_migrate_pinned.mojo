# =============================================================================
# test_migrate_pinned.mojo -- the shipped migrations are the ones that were released.
# =============================================================================
#
# The port of `the_shipped_migrations_are_unchanged` of crates/hostkeeper-coordinator/src/store/postgres/migrate_tests.rs:
# the 35 (number, name) pairs, the SHA-256 of each file in hex (the Rust test's PINNED table), and every file read
# by the header rule, the lint and the numbering. Added here: each embedded constant (`_migrations_a/b/c.mojo`) is the
# file the Rust crate embeds, byte for byte (test_data stages the files as migrations/<file>), because Mojo has no
# include_str and the constants are generated.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from crypto import hex_lower, sha256

from hostkeeper_coordinator_store.migrate import (
    MigrationError,
    OlderReleases,
    checked,
    migration,
    shipped,
)


@fieldwise_init
struct Pinned(Copyable, Movable):
    var version: Int
    var name: String
    var sha256: String
    var refuse: Bool


def _pinned() -> List[Pinned]:
    """The SHA-256 of each shipped migration file, in hex. A shipped migration is never edited: a change is a migration
    of its own, so these only grow."""
    var out = List[Pinned]()
    out.append(Pinned(1, "state", "6bbe0733ad81d8ae91f252c45653ab9bb3e08cc5f5bd7707f75b087042e540f5", True))
    out.append(Pinned(2, "first_serving", "f0f413e9d9c8347115e4ee48e86ec6972525b3e8e13d45ba8694517f7197ae74", True))
    out.append(Pinned(3, "generations", "f08728227dac47c098dc32e55d8d40e0727379678205830ef1b5729a6882ac23", True))
    out.append(Pinned(4, "releases", "ac5c3d331b404227ee7de2955e1d559b1c2a7644744e91418d7d6e5f357bc86a", False))
    out.append(Pinned(5, "mdm_devices", "9ffd9dc58ad104072ebccea2c3b570a4f8879f40d2b5271197dd30706ed273d0", False))
    out.append(Pinned(6, "host_running", "02a0c986c0884717965f5526d7af642322c78fdedb115e7809522bf2ef0dd789", False))
    out.append(Pinned(7, "repositories", "afe77486621ecacc805b7892be3aeca7e1549d74129b49e68ee1b5c05206cb66", False))
    out.append(Pinned(8, "host_groups", "3122feea58f3c4327d4ff2416b287ec7c01abf340c6532b0df49243d72efa7ae", True))
    out.append(Pinned(9, "service_repository", "b4ad7fd88245f9047d58d41dec88dc8cae678a51cfdab4180568c4fc8819abaf", False))
    out.append(Pinned(10, "accounts", "8961fcf301e4b8c9894913ca695bb7b3aab8b461bae0e28c3a7a5701c3bd14b9", False))
    out.append(Pinned(11, "mdm", "d3656f75d7e6b204b0a7edfe8512ad74ea9c33098561f6f671b006ee864fdfa0", False))
    out.append(Pinned(12, "mdm_setup", "92d720d9a443e560b9367dc7093714eb29c57ffe247dfae871a3f373b38dc637", False))
    out.append(Pinned(13, "host_group_all", "f8bdbbea8749eb3037852fa02083730f8a9c28bb20132269f3c76fc049b403fa", False))
    out.append(Pinned(14, "trusted_publishers", "cb7fad3a059f9935f50b22dfc673ffb620df403a2befed1854dedd21d26f4475", False))
    out.append(Pinned(15, "lab_layout", "8e1591153ecc4007f3de3a5bc2b25c3edf418997504dcbbadab39cc8f48378ee", False))
    out.append(Pinned(16, "lab_devices", "5dc09c0a65064c2fa99076182870c43cffc07d94894b7cdaadf7385e2a07d3f9", False))
    out.append(Pinned(17, "lab_sleds", "719f9fd937596c6c701a9983a84eeb6105822f663b50edf29b654e427731c869", False))
    out.append(Pinned(18, "remove_host_group_all", "1500ba573e6baf8ce359c6dafa72e6f03314153d4a4619fd49e8444ea32ca271", False))
    out.append(Pinned(19, "tx_ledger", "eba7812553739ea55e1f800be9b86d44d4598081d2d992d9e3fd35d4309a5e13", False))
    out.append(Pinned(20, "ssh_certs", "c35c5def1fc077bc830efda7e4758eca0ff652cd85105787971ba2627003b835", False))
    out.append(Pinned(21, "ssh_tunnels", "6f71a4b2b1dfea1460b2a17ff22e7f3430d3742ee56ae8d18cf5f45244eea969", False))
    out.append(Pinned(22, "instances", "31503dab493d068923fd5e56c68358d533632f26b4cc248f75f0f11bf23efcee", False))
    out.append(Pinned(23, "state_versions", "b248d6568a19dd7384516ce3e37eb4a713b3aaa4e7d7e87369d17672ba3f4e16", False))
    out.append(Pinned(24, "fleet", "bd9d822bd667f88e359273243a6e8a6fbc03da70ec7b9b43061549957ff479c2", False))
    out.append(Pinned(25, "sessions_and_jobs", "75e794e319188aaa9a3f1f90d56e91a11d7bc4de3f90238387f706073ef49a5c", False))
    out.append(Pinned(26, "decisions", "a9794c329512127dc0cf521b647e252e03763b9f4dafa86afb184c0db577a350", False))
    out.append(Pinned(27, "audit_api_token", "d1d98edc4974a5557d01f9a07fb8b1317c8efa178e615c3162ae1bc53e0754e7", False))
    out.append(Pinned(28, "xcode_releases", "7a6785b03382708c0a4fca52b57bbd43cd06ad758623458b02844004bf7498ef", False))
    out.append(Pinned(29, "maintenance_runs", "f5582ae1f6734836fdd0f6ca9671620ce3d20693d78f139d5dc18976940f364b", False))
    out.append(Pinned(30, "maintenance_turns", "ae21139aefdab5526ac4066bd6a7762fff6ebd149eb93929359eeb80ae4d328f", False))
    out.append(Pinned(31, "maintenance_operator", "6902f3912bcbb277157eecc3318b32923e32b02d226d7f72ca34df40ee5b9c35", False))
    out.append(Pinned(32, "maintenance_xcode_check", "99e2d2bffe9020f98f81a12320805b1167bee0f6669f066eeb27e9f8c8d1b793", False))
    out.append(Pinned(33, "hardware_events", "e260fd9b815ac15f8e9d7068a3f14e9145495df07c105631db4e7eed3fab4ec7", False))
    out.append(Pinned(34, "host_baselines", "a4536fc561412c3d2c7dda34ff9e5fc9315f03b6461676b13b0c65d169eb198c", False))
    out.append(Pinned(35, "service_unhealthy", "e286fa5f733bf855aed6221f0712e2f41ca3dbc490f7e856cf5aa9d6a74f1a2a", False))
    return out^


def _file_name(version: Int, name: String) -> String:
    var number = String(version)
    while number.byte_length() < 4:
        var prefixed = "0" + number
        number = prefixed^
    return "migrations/" + number + "_" + name + ".sql"


def _read(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def _sha256_hex(text: String) -> String:
    var digest = sha256(text.as_bytes())
    return hex_lower(Span(digest))


# Proves the migrations this build ships are the ones that were released: their numbers and names are exactly the 35 of
# the Rust crate, in order, and each text's SHA-256 is the pinned one. Catches an edit to a shipped migration (a database
# that ran the old text would differ from one that runs the new) and a constant the generator wrote out of order.
def test_the_shipped_migrations_are_unchanged() raises:
    var set = shipped()
    var pinned = _pinned()
    assert_equal(len(set), 35)
    assert_equal(len(pinned), 35)
    for i in range(35):
        assert_equal(set[i].version, pinned[i].version)
        assert_equal(set[i].name, pinned[i].name)
        assert_equal(_sha256_hex(set[i].sql), pinned[i].sha256, msg=pinned[i].name)


# Proves every shipped migration passes the header rule, the lint and the numbering, and that exactly the first three
# and `host_groups` say older releases must not run on them. Catches a shipped file the runner would refuse at every
# start, and a header that says the wrong thing about older releases.
def test_every_shipped_migration_passes_and_says_what_older_releases_may_do() raises:
    var read = checked(shipped())
    var pinned = _pinned()
    assert_equal(len(read), 35)
    for i in range(35):
        assert_equal(read[i].version, pinned[i].version)
        assert_equal(read[i].name, pinned[i].name)
        var want = OlderReleases.REFUSE if pinned[i].refuse else OlderReleases.MAY_RUN
        assert_true(read[i].older == OlderReleases(want), msg=pinned[i].name)
        assert_equal(read[i].sql, shipped()[i].sql)


# Proves each embedded constant is, byte for byte, the file of the Rust crate that test_data stages. Catches a generated
# constant that drifted from its file (a missed newline, a changed escape).
def test_each_embedded_migration_is_its_file_byte_for_byte() raises:
    var set = shipped()
    for entry in set:
        var file = _read(_file_name(entry.version, entry.name))
        assert_equal(entry.sql.byte_length(), file.byte_length(), msg=entry.name)
        assert_true(entry.sql == file, msg=entry.name)


# Proves the header rule reads each shipped file's first line: 1, 2, 3 and 8 are `refuse`, every other one `may-run`,
# read straight from the staged files (not the constants). Catches a rule line edited in a file and not in its constant.
def test_the_header_of_each_staged_file_names_its_rule() raises:
    var pinned = _pinned()
    var refuse = 0
    for entry in pinned:
        var file = _read(_file_name(entry.version, entry.name))
        var made = migration(entry.version, entry.name, file)
        var want = OlderReleases.REFUSE if entry.refuse else OlderReleases.MAY_RUN
        assert_true(made.older == OlderReleases(want), msg=entry.name)
        if entry.refuse:
            refuse += 1
            assert_true(entry.version == 1 or entry.version == 2 or entry.version == 3 or entry.version == 8)
    assert_equal(refuse, 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
