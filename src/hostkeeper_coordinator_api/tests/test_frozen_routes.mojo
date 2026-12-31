# =============================================================================
# test_frozen_routes.mojo -- the frozen JSON routes through the entry point of the listeners.
# =============================================================================
#
# Owned by group G10. What this file proves: every recorded sequence of `recorded/sequences` (what kbf's update coordinator answered, step by
# step), replayed through `route` (the entry point that serves gRPC and the gateway beside the JSON routes) over a coordinator with no
# enrollment (`BareRig`), answers with the recorded status and the exact recorded body bytes; the sequences that cover the desired, status,
# convergence, operator and heartbeat routes are among them. Serving gRPC and the gateway moves none of the JSON routes' bytes.
#
# Ports `crates/hostkeeper-coordinator/tests/frozen_routes.rs::the_frozen_json_routes_are_byte_identical`. The replay engine is the library's
# `replay_all` (tested apart, in `test_replay_engine`); `test_data` maps `recorded/sequences/`, `recorded/services.toml` and
# `recorded/kbf.services.toml`.
#
# Differences from the Rust: the Rust engine replays through a tokio `route` and a scratch directory; the Mojo one runs `route` over a
# `BareRig` whose clock the step's `at_secs` sets. The failure text keeps the Rust's: "N of M sequences differ through route:" and the
# differences, one to a line.
# =============================================================================

from std.os import listdir
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_testkit.oidc_issuer import STATIC_ISSUER, TestKey, config_text, good_claims, jwks_of, mint, test_keys

from hostkeeper_coordinator_api.replay import CiMinter, Difference, replay_all

comptime SEQUENCES: StaticString = "recorded/sequences/"
comptime SERVICES_TOML: StaticString = "recorded/services.toml"
comptime SERVICES_DIR: StaticString = "recorded"

def routes() -> List[Tuple[StaticString, StaticString]]:
    var out = List[Tuple[StaticString, StaticString]]()
    out.append((StaticString("02-farm-restart"), StaticString("heartbeat and restart")))
    out.append((StaticString("08-halt-raise-hold-clear"), StaticString("operator")))
    out.append((StaticString("13-kbf-status-and-convergence-bytes"), StaticString("desired, status, convergence")))
    out.append((StaticString("14-v0018-updater-and-deploy-farm"), StaticString("desired and heartbeat")))
    return out^


struct KitMinter(CiMinter, Movable):
    """CI's tokens as the testkit mints them: its first key under its issuer, a fresh token id for each (a token id is spent on first use)."""

    var minted: Int

    def __init__(out self):
        self.minted = 0

    def ci(mut self, services: Optional[List[String]]) -> String:
        self.minted += 1
        try:
            return mint(test_keys()[0], good_claims(STATIC_ISSUER, String("frozen-", self.minted)))
        except:
            return String()

    def allow_text(self, services: Optional[List[String]]) -> String:
        var text = config_text(STATIC_ISSUER)
        if services:
            var listed = String()
            for n in range(len(services.value())):
                if n > 0:
                    listed += ", "
                listed += String('"', services.value()[n], '"')
            text += String("services = [", listed, "]\n")
        return text^

    def jwks(self) -> String:
        try:
            var keys = List[TestKey]()
            keys.append(test_keys()[0].copy())
            return jwks_of(keys)
        except:
            return String()


def sequence_stems() raises -> List[String]:
    """The stems of the `.json` files of the recorded sequences, sorted."""
    var stems = List[String]()
    for name in listdir(String(SEQUENCES)):
        if String(name).endswith(".json"):
            stems.append(String(String(name)[byte=0 : String(name).byte_length() - 5]))
    for i in range(1, len(stems)):
        var j = i
        while j > 0 and stems[j] < stems[j - 1]:
            var held = stems[j].copy()
            stems[j] = stems[j - 1].copy()
            stems[j - 1] = held^
            j -= 1
    return stems^


# Proves: every call of every recorded sequence (the heartbeat, `/v1/desired`, `/v1/operator`, `/v1/status` and `/v1/convergence` of the JSON
# routes) answers, through `route`, with the status and the exact body bytes that are recorded; the sequences named in `ROUTES` are among those
# replayed, so the desired, status, convergence and operator routes are all covered.
# Catches: a route that changes a byte of a frozen answer once the listener serves gRPC and the gateway beside it; a sequence directory that is
# missing, so that nothing is replayed.
def test_the_frozen_json_routes_are_byte_identical() raises:
    """Proves: at least 30 sequences, the four named ones among them, and no difference through `route`."""
    var stems = sequence_stems()
    assert_true(len(stems) >= 30, String("the recorded sequences are missing: ", len(stems)))
    var covers = routes()
    for covered in covers:
        var found = False
        for stem in stems:
            if stem == covered[0]:
                found = True
        assert_true(found, String("the sequence ", covered[0], " (", covered[1], ") is not recorded"))
    var files = List[Tuple[String, String]]()
    for stem in stems:
        files.append((stem.copy(), Path(String(SEQUENCES) + stem + ".json").read_text()))
    var services = Path(String(SERVICES_TOML)).read_text()
    var differences = replay_all(files, services, String(SERVICES_DIR), KitMinter())
    var report = String()
    var failed = List[String]()
    for difference in differences:
        report += String("\n", difference.file, ": step ", difference.step, " (", difference.name, "): ", difference.what)
        var seen = False
        for name in failed:
            if name == difference.file:
                seen = True
        if not seen:
            failed.append(difference.file.copy())
    assert_equal(
        len(failed), 0, String(len(failed), " of ", len(stems), " sequences differ through route:", report)
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
