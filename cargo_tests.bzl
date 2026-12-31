"""The test targets of a member of this workspace, found by name in the generated build table (buildrules.lock.bzl), which names each unit by a
hash of what it is built from: `cargo_test_binary`, the test binary of one Cargo test target, and `cargo_tests`, every test of a member as a
target `buck2 test` runs. A name the table does not have fails here, naming it.
"""

load("//:buildrules.lock.bzl", "UNITS")

def _tests(crate):
    """The uids of the tests of the member `crate` (its unit tests and integration tests, with no feature), sorted."""
    return sorted([
        uid
        for uid, u in UNITS.items()
        if u["source"] == "path" and u["crate"] == crate and u["mode"] == "test" and u["features"] == []
    ])

def _target(uid):
    return "//{}:{}".format(UNITS[uid]["path"], uid.replace(":", "_"))

def cargo_test_binary(crate, test):
    """The target whose output is the compiled binary of the integration test `test` of the member `crate` (buildrules' `<unit>__bin`)."""
    found = [uid for uid in _tests(crate) if UNITS[uid]["target_name"] == test and UNITS[uid]["target_kind"] == ["test"]]
    if len(found) != 1:
        fail("{}: the build table has {} integration tests named {}, not one: {}".format(crate, len(found), test, found))
    return _target(found[0]) + "__bin"

def cargo_tests(crate):
    """The run of every test of the member `crate`, each a target `buck2 test` runs (buildrules' `test_run`)."""
    found = _tests(crate)
    if not found:
        fail("{}: the build table has no test of it".format(crate))
    return [_target(uid) for uid in found]
