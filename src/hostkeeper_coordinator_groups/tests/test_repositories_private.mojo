# =============================================================================
# test_repositories_private.mojo -- private repositories in the registry: the credential file `Repositories.Put` checks, and what
# the audit entry and the answers say of it.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/repository_private_tests.rs: a_private_put_with_an_unusable_credential_file_is_refused,
# a_private_entry_breaks_the_registry_rules_as_invalid_request, a_private_put_is_audited_with_its_access_and_the_credential_path_only,
# list_and_get_answer_a_private_entry_as_held, and the fake's half of a_private_entry_survives_a_restart_on_the_fake_and_on_the_files.
#
# Not ported: the FIFO case of the first test (the package has no `mkfifo`; the rule is `read_secret`'s, whose test is in
# hostkeeper_wire); the files' half of the restart test (the files backend is not ported); the record and the registry file of a
# private entry (`the_record_of_a_private_entry_...` and `a_registry_file_with_a_private_entry_...`), which are of
# crates/hostkeeper-coordinator/src/repositories.rs and are not ported under these names. The third of them,
# `the_private_channels_are_those_of_the_private_entries`, is ported by the store as
# test_the_private_channels_are_the_channels_of_the_private_entries in its test_types_repositories.mojo.
# =============================================================================

from std.os import mkdir, rmdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.at_calls import at_cwd, fchmodat, symlinkat

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import PutRepositoryRequest, RepositoriesRefusal
from proto_codec import encode_json

from hostkeeper_coordinator_store.repositories import put_reason

from hostkeeper_coordinator_fleet.testing_releases import komira

from hostkeeper_coordinator_groups.operator_repositories import repositories_put
from hostkeeper_coordinator_groups.testing import GroupsRig, caller
from hostkeeper_coordinator_groups.testing_prerequisites import Scratch
from hostkeeper_coordinator_groups.testing_repositories import (
    SECRET,
    credential_in,
    fingerprint,
    list_all,
    names_of,
    private,
    registered,
    rig_on,
    seeded_fake,
)

comptime _R = RepositoriesRefusal
comptime URI: StaticString = "https://priv.example.com/apt"


def _put_number(rig: GroupsRig, repository: Repository) -> Int:
    """The number of the refusal of a `Put` of `repository`, or -1 when it was made."""
    try:
        _ = repositories_put(rig.c, caller(), PutRepositoryRequest(Optional[Repository](repository.copy()), String("a private one")))
    except refused:
        return refused.number
    return -1


def _file(mut scratch: Scratch, name: String, text: List[UInt8], mode: Int) raises -> String:
    """The file `name` of `scratch` holding `text`, of mode `mode`."""
    var path = scratch.write_bytes(name, text)
    fchmodat(at_cwd(), path, mode)
    return path^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _filled(count: Int) -> List[UInt8]:
    return List[UInt8](length=count, fill=UInt8(97))


# Proves: a `Put` of a private repository whose credential file is absent, a link, a directory, readable by group or other, empty,
# only a newline, two lines, holding a control character or a non-ASCII byte, or longer than 4096 bytes is refused
# `credential_unusable`, and the registry, its generation and the audit are as they were; a file of 0600 or 0400, with or without a
# final newline, up to 4096 bytes, is put.
# Catches: a credential accepted that the origin read would then fail on, or a sloppy file (readable by others, followed through a
# link) trusted.
def test_a_private_put_with_an_unusable_credential_file_is_refused() raises:
    var rig = rig_on(seeded_fake())
    var scratch = Scratch()
    var good = credential_in(scratch, "good", String(SECRET) + "\n")
    var link = scratch.path("link")
    symlinkat(good, at_cwd(), link)
    scratch.remember("link")
    var folder = scratch.path("folder")
    mkdir(folder)
    var paths = List[String]()
    paths.append(scratch.path("absent"))
    paths.append(link.copy())
    paths.append(folder.copy())
    paths.append(_file(scratch, "group", _bytes(SECRET), 0o640))
    paths.append(_file(scratch, "other", _bytes(SECRET), 0o604))
    paths.append(_file(scratch, "empty", List[UInt8](), 0o600))
    paths.append(_file(scratch, "newline", _bytes("\n"), 0o600))
    paths.append(_file(scratch, "two", _bytes("Bearer a\nBearer b\n"), 0o600))
    paths.append(_file(scratch, "control", _bytes("Bearer a\tb"), 0o600))
    paths.append(_file(scratch, "carriage", _bytes("Bearer a\r\n"), 0o600))
    paths.append(_file(scratch, "bytes", _bytes(String("Bearer ") + chr(0xE9)), 0o600))
    paths.append(_file(scratch, "long", _filled(4097), 0o600))
    for i in range(len(paths)):
        assert_equal(
            _put_number(rig, private("priv", URI, names_of("web"), 1, paths[i])),
            _R.REPOSITORIES_REFUSAL_CREDENTIAL_UNUSABLE,
        )
    assert_equal(list_all(rig).generation, 0)
    assert_equal(len(rig.c.core.ops.audit_after(0)), 0)

    var okay = List[String]()
    okay.append(_file(scratch, "plain", _bytes(SECRET), 0o600))
    okay.append(_file(scratch, "read-only", _bytes(String(SECRET) + "\n"), 0o400))
    okay.append(_file(scratch, "longest", _filled(4096), 0o600))
    var longest_line = _filled(4095)
    longest_line.append(10)
    okay.append(_file(scratch, "longest-line", longest_line, 0o600))
    for i in range(len(okay)):
        assert_equal(_put_number(rig, private("priv", URI, names_of("web"), 1, okay[i])), -1)
    assert_equal(list_all(rig).generation, 4)
    rmdir(folder)
    scratch.finish()


# Proves: a private entry is put as the other rules of the registry judge it: a credential file on a public entry, none on a
# private one, and a path that is not absolute are `invalid_request`.
# Catches: the rules of `check_repository` dropped from the operator's call.
def test_a_private_entry_breaks_the_registry_rules_as_invalid_request() raises:
    var rig = rig_on(seeded_fake())
    var scratch = Scratch()
    var good = credential_in(scratch, "good", SECRET)
    var public_with_file = komira(1)
    public_with_file.credential_file = good.copy()
    var bare = private("priv", URI, names_of("web"), 1, "")
    var relative = private("priv", URI, names_of("web"), 1, "credential")
    assert_equal(_put_number(rig, public_with_file), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    assert_equal(_put_number(rig, bare), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    assert_equal(_put_number(rig, relative), _R.REPOSITORIES_REFUSAL_INVALID_REQUEST)
    assert_equal(list_all(rig).generation, 0)
    scratch.finish()


# Proves: the audit entry of a private `Put` ends `access hosts credential <path>`, the file's path and no byte of its content, by
# exact equality; a public `Put`'s reason is as it was.
# Catches: a credential's bytes in the audit ring or an audit entry that does not say the repository is private.
def test_a_private_put_is_audited_with_its_access_and_the_credential_path_only() raises:
    var rig = rig_on(seeded_fake())
    var scratch = Scratch()
    var path = credential_in(scratch, "audit", SECRET)
    var entry = private("priv", URI, names_of("web", "db"), 1, path)
    assert_equal(_put_number(rig, entry), -1)
    var key = fingerprint(entry.keyring)
    var expected = (
        String("a private one: priv ") + String(URI) + " suites web,db fingerprints " + key + " access hosts credential " + path
    )
    var all = rig.c.core.ops.audit_after(0)
    assert_equal(all[len(all) - 1].reason.value(), expected)
    assert_equal(put_reason("a private one", entry), expected)
    assert_false("s3cret" in expected)
    assert_equal(
        put_reason("why", komira(1)),
        String("why: komira https://packages.example.com/apt suites testing,stable fingerprints ") + fingerprint(komira(1).keyring),
    )
    scratch.finish()


# Proves: `Get` and `List` answer a private entry as held, `access` and `credential_file` included (the path is not secret), and
# `List` without the keyring only.
# Catches: an answer that drops the fields of a private entry.
def test_list_and_get_answer_a_private_entry_as_held() raises:
    var rig = rig_on(seeded_fake())
    var scratch = Scratch()
    var path = credential_in(scratch, "answers", SECRET)
    var entry = private("priv", URI, names_of("web"), 1, path)
    var done = repositories_put(
        rig.c, caller(), PutRepositoryRequest(Optional[Repository](entry.copy()), String("a private one"))
    )
    assert_equal(encode_json(done.repository.value().repository.value()), encode_json(entry))
    assert_equal(encode_json(registered(rig, "priv").repository.value()), encode_json(entry))
    var listed = list_all(rig)
    var bare = entry.copy()
    bare.keyring = List[UInt8]()
    var found = -1
    for i in range(len(listed.repositories)):
        if listed.repositories[i].repository.value().name == "priv":
            found = i
    assert_true(found >= 0)
    assert_equal(encode_json(listed.repositories[found].repository.value()), encode_json(bare))
    scratch.finish()


# Proves: a private entry survives a restart on the fake store: `access` and `credential_file` are as put.
# Catches: a private entry that is kept as a public one.
def test_a_private_entry_survives_a_restart_on_the_fake() raises:
    var fake = seeded_fake()
    var rig = rig_on(fake)
    var scratch = Scratch()
    var path = credential_in(scratch, "restart", SECRET)
    var entry = private("priv", URI, names_of("web"), 1, path)
    assert_equal(_put_number(rig, entry), -1)
    rig.restart()
    assert_equal(encode_json(registered(rig, "priv").repository.value()), encode_json(entry))
    scratch.finish()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
