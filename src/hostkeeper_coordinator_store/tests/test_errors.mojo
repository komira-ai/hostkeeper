# =============================================================================
# test_errors.mojo -- the errors of the store write the text of their Rust
# `#[error("...")]`, and the conversions between them are the Rust ones.
# =============================================================================
#
# No Rust test checks these texts one by one; the Rust tests of the store compare
# them where they matter (the refusal texts of the operator API, the start-up
# refusals). Each expected text here is the format string of the Rust enum, filled
# in. Differences from Rust: an `io::Error` is an `IoError` (its kind and the text
# it displays), a `PathBuf` is a `String`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors import (
    DesiredError,
    IoError,
    JtiError,
    OpsError,
    RegistryError,
    StoreError,
    VerdictsError,
)
from hostkeeper_coordinator_store.errors_accounts import AccountsError, TokenNameError
from hostkeeper_coordinator_store.errors_backend import BackendError, ops_of_backend
from hostkeeper_coordinator_store.errors_layout import LayoutError


def _disk() -> IoError:
    return IoError.other("disk full")


# Proves an io error displays its message and keeps its kind, and that two differ by either. Catches a Display that
# writes the kind, or an equality that ignores one of the two.
def test_an_io_error_displays_its_message() raises:
    var e = IoError.other("disk full")
    assert_equal(String(e), "disk full")
    assert_equal(e.kind, "Other")
    assert_equal(IoError.already_exists("x").kind, "AlreadyExists")
    assert_true(e == _disk())
    assert_true(e != IoError.already_exists("disk full"))
    assert_true(e != IoError.other("disk empty"))
    assert_equal(IoError("NotFound", "no").kind, "NotFound")
    assert_equal(String(IoError.NOT_FOUND), "NotFound")
    assert_equal(String(IoError.PERMISSION_DENIED), "PermissionDenied")


# Proves each registry refusal reads as Rust's: the malformed one after `digests: `, the version one with the key in
# `{:?}`. Catches a key written without quotes or escapes.
def test_a_registry_error_reads_as_rust_writes_it() raises:
    assert_equal(String(RegistryError.malformed("expected value")), "digests: expected value")
    assert_equal(String(RegistryError.version("v\"1")), 'digests: "v\\"1" is not a version')
    assert_true(RegistryError.version("a") == RegistryError.version("a"))
    assert_true(RegistryError.version("a") != RegistryError.malformed("a"))
    assert_true(RegistryError.version("a") != RegistryError.version("b"))


# Proves each refusal of the desired state reads as Rust's `#[error]`, the count with the limit, the conflict with both
# generations in Rust's order (now, then asked), and the registry transparent. Catches a changed word, the two
# generations swapped and a registry text wrapped.
def test_a_desired_error_reads_as_rust_writes_it() raises:
    assert_equal(String(DesiredError.malformed("missing field `x`")), "the desired state is malformed: missing field `x`")
    assert_equal(String(DesiredError.count()), "a count is over 10000")
    assert_equal(String(DesiredError.unknown_service()), "no such service")
    assert_equal(
        String(DesiredError.no_legacy_service()), "the file holds one desired state and no legacy service is set"
    )
    assert_equal(
        String(DesiredError.of_registry(RegistryError.malformed("bad"))), "digests: bad"
    )
    assert_equal(String(DesiredError.index_invalid("too big")), "index_invalid: too big")
    assert_equal(
        String(DesiredError.index_digest_mismatch()),
        "index_digest_mismatch: the release index does not have the digest named",
    )
    assert_equal(
        String(DesiredError.generation_conflict(3, 5)), "generation_conflict: the service's generation is 5, not 3"
    )
    assert_equal(
        String(DesiredError.unrecorded()), "the desired-state store keeps no generation or write id"
    )


# Proves only the two refusals of a release index have a reason token. Catches a reason given to another error or taken
# from a changed name.
def test_only_the_index_refusals_have_a_reason() raises:
    assert_equal(DesiredError.index_invalid("x").reason().value(), "index_invalid")
    assert_equal(DesiredError.index_digest_mismatch().reason().value(), "index_digest_mismatch")
    assert_false(Bool(DesiredError.malformed("x").reason()))
    assert_false(Bool(DesiredError.count().reason()))
    assert_false(Bool(DesiredError.generation_conflict(1, 2).reason()))


# Proves desired errors are equal field by field: the kind, the text, the generations and the registry error. Catches an
# equality that ignores one of them.
def test_desired_errors_compare_by_every_field() raises:
    assert_true(DesiredError.generation_conflict(1, 2) == DesiredError.generation_conflict(1, 2))
    assert_true(DesiredError.generation_conflict(1, 2) != DesiredError.generation_conflict(2, 2))
    assert_true(DesiredError.generation_conflict(1, 2) != DesiredError.generation_conflict(1, 3))
    assert_true(DesiredError.malformed("a") != DesiredError.malformed("b"))
    assert_true(DesiredError.count() != DesiredError.unknown_service())
    assert_true(
        DesiredError.of_registry(RegistryError.version("a")) != DesiredError.of_registry(RegistryError.version("b"))
    )


# Proves a store error writes the path first for each of its three kinds, and the invalid one the desired error after
# it. Catches the path dropped or the not-synced text changed.
def test_a_store_error_reads_as_rust_writes_it() raises:
    assert_equal(String(StoreError.io("/state", _disk())), "/state: disk full")
    assert_equal(
        String(StoreError.not_synced("/dir", _disk())), "/dir: written, but the directory was not synced: disk full"
    )
    assert_equal(
        String(StoreError.invalid_state("/state", DesiredError.count())), "/state: a count is over 10000"
    )
    var a = StoreError.io("/p", _disk())
    assert_true(a == StoreError.io("/p", _disk()))
    assert_true(a != StoreError.io("/q", _disk()))
    assert_true(a != StoreError.io("/p", IoError.other("x")))
    assert_true(a != StoreError.not_synced("/p", _disk()))
    assert_true(
        StoreError.invalid_state("/p", DesiredError.count()) != StoreError.invalid_state("/p", DesiredError.unknown_service())
    )


# Proves each ops error reads as Rust's: the io one transparent, the invalid one with its path, the audit one with its
# cause, the changed one in full and the newer one with the schema this build reads. Catches a wrapped io text or a
# changed word of the long texts.
def test_an_ops_error_reads_as_rust_writes_it() raises:
    assert_equal(String(OpsError.io(StoreError.io("/s", _disk()))), "/s: disk full")
    assert_equal(String(OpsError.invalid("/ops", "bad mark")), "/ops: bad mark")
    assert_equal(
        String(OpsError.audit_unavailable(_disk())),
        "the audit file could not be appended to, so the change is not made: disk full",
    )
    assert_equal(
        String(OpsError.desired_changed()),
        "the desired state changed in the store after this change was staged on it: nothing changed, and the change is"
        " to be decided again on the state as stored",
    )
    assert_equal(
        String(OpsError.newer("/ops", 2)),
        "/ops: schema 2 is newer than the 1 this build reads; starting would ignore what it holds (a halt, an"
        " exclusion), so move it aside to start without it",
    )
    var a = OpsError.newer("/ops", 2)
    assert_true(a == OpsError.newer("/ops", 2))
    assert_true(a != OpsError.newer("/ops", 3))
    assert_true(a != OpsError.newer("/o", 2))
    assert_true(OpsError.invalid("a", "b") != OpsError.invalid("a", "c"))
    assert_true(OpsError.audit_unavailable(_disk()) != OpsError.audit_unavailable(IoError.other("x")))
    assert_true(OpsError.io(StoreError.io("a", _disk())) != OpsError.io(StoreError.io("b", _disk())))
    assert_true(OpsError.desired_changed() == OpsError.desired_changed())
    assert_true(OpsError.desired_changed() != OpsError.invalid("", ""))


# Proves the verdicts and jti errors read as Rust's, with the closing advice of each. Catches the advice dropped or
# the line number off.
def test_the_verdicts_and_jti_errors_read_as_rust_writes_them() raises:
    assert_equal(String(VerdictsError.io(StoreError.io("/v", _disk()))), "/v: disk full")
    assert_equal(
        String(VerdictsError.invalid("/v", "bad host")),
        "/v: bad host; the coordinator does not guess which verdicts it acknowledged, so fix or remove the file to start",
    )
    assert_true(VerdictsError.invalid("a", "b") == VerdictsError.invalid("a", "b"))
    assert_true(VerdictsError.invalid("a", "b") != VerdictsError.invalid("a", "c"))
    assert_true(VerdictsError.invalid("a", "b") != VerdictsError.invalid("c", "b"))
    assert_true(VerdictsError.io(StoreError.io("a", _disk())) != VerdictsError.io(StoreError.io("b", _disk())))
    assert_equal(String(JtiError.io("/j", _disk())), "/j: disk full")
    assert_equal(
        String(JtiError.malformed("/j", 7)),
        "/j: line 7 is not `<jti> <until>`; the coordinator does not guess which tokens were spent, so fix or remove the"
        " line to start",
    )
    assert_true(JtiError.malformed("/j", 7) == JtiError.malformed("/j", 7))
    assert_true(JtiError.malformed("/j", 7) != JtiError.malformed("/j", 8))
    assert_true(JtiError.malformed("/j", 7) != JtiError.malformed("/k", 7))
    assert_true(JtiError.io("/j", _disk()) != JtiError.io("/j", IoError.other("x")))
    assert_true(JtiError.io("/j", _disk()) != JtiError.malformed("/j", 0))


# Proves a token name error reads as Rust's. Catches the reserved name left out of the text.
def test_a_token_name_error_reads_as_rust_writes_it() raises:
    assert_equal(String(TokenNameError.grammar()), "a token name is 1 to 32 bytes of a-z, 0-9 and -")
    assert_equal(
        String(TokenNameError.reserved("ci")),
        "a token may not be named ci: the audit uses that name for changes that are not an operator's",
    )
    assert_true(TokenNameError.reserved("ci") == TokenNameError.reserved("ci"))
    assert_true(TokenNameError.reserved("ci") != TokenNameError.reserved("x"))
    assert_true(TokenNameError.reserved("ci") != TokenNameError.grammar())


# Proves each accounts error reads as Rust's, the hash one with the limit of 512 bytes, the shared digest with the two
# names in the order given. Catches a changed word, a wrong limit or the names swapped.
def test_an_accounts_error_reads_as_rust_writes_it() raises:
    assert_equal(String(AccountsError.io(StoreError.io("/a", _disk()))), "/a: disk full")
    assert_equal(
        String(AccountsError.invalid("users", "bad hash")),
        "users: bad hash; the coordinator does not guess which users and tokens exist, so fix or remove the file to start",
    )
    assert_equal(
        String(AccountsError.of_name("Bad", TokenNameError.grammar())),
        "Bad: a token name is 1 to 32 bytes of a-z, 0-9 and -",
    )
    assert_equal(String(AccountsError.taken("ana")), "the name ana is already a user's or a token's")
    assert_equal(String(AccountsError.no_user("ana")), "there is no user named ana")
    assert_equal(String(AccountsError.no_token("ci-ops")), "there is no API token named ci-ops")
    assert_equal(String(AccountsError.last_enabled()), "the last enabled user cannot be disabled or deleted")
    assert_equal(
        String(AccountsError.hash("ana")),
        "the password hash of ana is not an Argon2id PHC string of at most 512 bytes",
    )
    assert_equal(
        String(AccountsError.digest("ci-ops")), "the sha256 of the token ci-ops is not 64 lowercase hex digits"
    )
    assert_equal(
        String(AccountsError.shared_digest("a", "b")), "the tokens a and b have the same sha256"
    )


# Proves accounts errors are equal field by field. Catches an equality that ignores a name, a path or the cause.
def test_accounts_errors_compare_by_every_field() raises:
    var a = AccountsError.shared_digest("a", "b")
    assert_true(a == AccountsError.shared_digest("a", "b"))
    assert_true(a != AccountsError.shared_digest("a", "c"))
    assert_true(a != AccountsError.shared_digest("c", "b"))
    assert_true(AccountsError.taken("a") != AccountsError.taken("b"))
    assert_true(AccountsError.taken("a") != AccountsError.no_user("a"))
    assert_true(AccountsError.invalid("a", "b") != AccountsError.invalid("a", "c"))
    assert_true(AccountsError.invalid("a", "b") != AccountsError.invalid("c", "b"))
    assert_true(
        AccountsError.of_name("a", TokenNameError.grammar()) != AccountsError.of_name("a", TokenNameError.reserved("x"))
    )
    assert_true(
        AccountsError.io(StoreError.io("a", _disk())) != AccountsError.io(StoreError.io("b", _disk()))
    )


# Proves each layout error reads as Rust's: the taken name in `{:?}`, the rack bound with the height, the sled list
# joined by a comma and a space, the slot with its number. Catches a name written without quotes or a list joined wrong.
def test_a_layout_error_reads_as_rust_writes_it() raises:
    assert_equal(String(LayoutError.io(StoreError.io("/l", _disk()))), "/l: disk full")
    assert_equal(
        String(LayoutError.stored("layout_rows", "bad json")),
        "layout_rows: bad json; the coordinator does not guess where the hosts stand, so fix or remove the file to start",
    )
    assert_equal(String(LayoutError.invalid("a name is 1 to 64 bytes")), "a name is 1 to 64 bytes")
    assert_equal(String(LayoutError.name_taken("row \"a\"")), 'the name "row \\"a\\"" is taken')
    assert_equal(String(LayoutError.unknown_row("row-9")), "there is no row row-9")
    assert_equal(String(LayoutError.unknown_rack("rack-9")), "there is no rack rack-9")
    assert_equal(String(LayoutError.unknown_placement("web-1")), "web-1 is not placed")
    assert_equal(String(LayoutError.in_use("row-1")), "row-1 is not empty")
    assert_equal(
        String(LayoutError.overlap("rack-1", "web-1", "web-2")), "web-1 and web-2 share a U of rack-1"
    )
    assert_equal(
        String(LayoutError.out_of_rack("rack-1", "web-1", 42)), "web-1 is not within U 1 to 42 of rack-1"
    )
    assert_equal(String(LayoutError.unknown_device("sw-1")), "there is no device sw-1")
    assert_equal(String(LayoutError.unknown_sled("sled-1")), "there is no sled sled-1")
    var items = List[String]()
    assert_equal(String(LayoutError.sled_in_use("sled-1", items)), "sled-1 carries ")
    items.append("web-1")
    items.append("web-2")
    assert_equal(String(LayoutError.sled_in_use("sled-1", items)), "sled-1 carries web-1, web-2")
    assert_equal(
        String(LayoutError.slot_taken("sled-1", 2, "web-1", "web-2")), "web-1 and web-2 share slot 2 of sled-1"
    )
    assert_equal(String(LayoutError.capacity("100 racks")), "the layout holds at most 100 racks")


# Proves layout errors are equal field by field. Catches an equality that ignores one of the fields.
def test_layout_errors_compare_by_every_field() raises:
    var items = List[String]()
    items.append("a")
    var more = List[String]()
    more.append("b")
    var a = LayoutError.slot_taken("s", 1, "a", "b")
    assert_true(a == LayoutError.slot_taken("s", 1, "a", "b"))
    assert_true(a != LayoutError.slot_taken("t", 1, "a", "b"))
    assert_true(a != LayoutError.slot_taken("s", 2, "a", "b"))
    assert_true(a != LayoutError.slot_taken("s", 1, "c", "b"))
    assert_true(a != LayoutError.slot_taken("s", 1, "a", "c"))
    assert_true(LayoutError.sled_in_use("s", items) == LayoutError.sled_in_use("s", items))
    assert_true(LayoutError.sled_in_use("s", items) != LayoutError.sled_in_use("s", more))
    assert_true(LayoutError.out_of_rack("r", "s", 1) != LayoutError.out_of_rack("r", "s", 2))
    assert_true(LayoutError.out_of_rack("r", "s", 1) != LayoutError.out_of_rack("q", "s", 1))
    assert_true(LayoutError.out_of_rack("r", "s", 1) != LayoutError.out_of_rack("r", "t", 1))
    assert_true(LayoutError.stored("a", "b") != LayoutError.stored("a", "c"))
    assert_true(LayoutError.stored("a", "b") != LayoutError.stored("c", "b"))
    assert_true(LayoutError.io(StoreError.io("a", _disk())) != LayoutError.io(StoreError.io("b", _disk())))
    assert_true(LayoutError.invalid("a") != LayoutError.invalid("b"))


# Proves a backend error writes the text of the error it holds, and the spent one its own text. Catches a prefix added
# to a transparent error.
def test_a_backend_error_reads_as_the_error_it_holds() raises:
    var store = StoreError.io("/s", _disk())
    assert_equal(String(BackendError.of_desired(store)), "/s: disk full")
    assert_equal(String(BackendError.of_ops(OpsError.invalid("/o", "bad"))), "/o: bad")
    assert_equal(
        String(BackendError.of_verdicts(VerdictsError.io(store))), "/s: disk full"
    )
    assert_equal(String(BackendError.of_accounts(AccountsError.taken("ana"))), "the name ana is already a user's or a token's")
    assert_equal(String(BackendError.of_layout(LayoutError.unknown_row("row-1"))), "there is no row row-1")
    assert_equal(String(BackendError.of_jti(JtiError.io("/j", _disk()))), "/j: disk full")
    assert_equal(String(BackendError.spent()), "the token id is spent")


# Proves a backend error is equal to another of the same kind and content, and to none of another kind or content.
# Catches an equality that looks at the kind alone or at one of the six parts.
def test_backend_errors_compare_by_kind_and_content() raises:
    var store = StoreError.io("/s", _disk())
    assert_true(BackendError.spent() == BackendError.spent())
    assert_true(BackendError.of_desired(store) == BackendError.of_desired(store))
    assert_true(BackendError.of_desired(store) != BackendError.of_desired(StoreError.io("/t", _disk())))
    assert_true(BackendError.of_desired(store) != BackendError.spent())
    assert_true(BackendError.of_ops(OpsError.invalid("a", "b")) != BackendError.of_ops(OpsError.invalid("a", "c")))
    assert_true(BackendError.of_verdicts(VerdictsError.invalid("a", "b")) != BackendError.of_verdicts(VerdictsError.invalid("a", "c")))
    assert_true(BackendError.of_accounts(AccountsError.taken("a")) != BackendError.of_accounts(AccountsError.taken("b")))
    assert_true(BackendError.of_layout(LayoutError.unknown_row("a")) != BackendError.of_layout(LayoutError.unknown_row("b")))
    assert_true(BackendError.of_jti(JtiError.malformed("a", 1)) != BackendError.of_jti(JtiError.malformed("a", 2)))


# Proves into_store gives back the store error a file operation's error holds (the desired one, and the io one of the
# ops, verdicts, accounts and layout), and says every other error as an io error at the path `store` that holds its
# text. Catches an error of another kind passed off as a store error, or the path or text lost.
def test_into_store_keeps_a_file_error_and_says_every_other() raises:
    var store = StoreError.io("/s", _disk())
    assert_true(BackendError.of_desired(store).into_store() == store)
    assert_true(BackendError.of_ops(OpsError.io(store)).into_store() == store)
    assert_true(BackendError.of_verdicts(VerdictsError.io(store)).into_store() == store)
    assert_true(BackendError.of_accounts(AccountsError.io(store)).into_store() == store)
    assert_true(BackendError.of_layout(LayoutError.io(store)).into_store() == store)
    var said = BackendError.of_ops(OpsError.invalid("/o", "bad")).into_store()
    assert_true(said == StoreError.io("store", IoError.other("/o: bad")))
    assert_equal(String(said), "store: /o: bad")
    assert_true(BackendError.of_verdicts(VerdictsError.invalid("/v", "x")).into_store().kind == StoreError.IO)
    assert_true(BackendError.of_accounts(AccountsError.taken("a")).into_store().kind == StoreError.IO)
    assert_true(BackendError.of_layout(LayoutError.unknown_row("r")).into_store().kind == StoreError.IO)
    assert_equal(String(BackendError.of_jti(JtiError.io("/j", _disk())).into_store()), "store: /j: disk full")
    assert_equal(String(BackendError.spent().into_store()), "store: the token id is spent")


# Proves an ops error made from a backend error is the ops error itself when it is one, and otherwise an io error of the
# error as a store error. Catches an ops error wrapped a second time, or another error passed through unchanged.
def test_an_ops_error_of_a_backend_error() raises:
    var invalid = OpsError.invalid("/o", "bad")
    assert_true(ops_of_backend(BackendError.of_ops(invalid)) == invalid)
    var store = StoreError.io("/s", _disk())
    assert_true(ops_of_backend(BackendError.of_desired(store)) == OpsError.io(store))
    assert_true(ops_of_backend(BackendError.spent()) == OpsError.io(StoreError.io("store", IoError.other("the token id is spent"))))


# Proves into_io gives the replay as an AlreadyExists error and every other error as Other, each with the error's text.
# Catches a replay that does not read as a replay to the caller of the spent-ids adapter.
def test_into_io_marks_a_replay_as_already_existing() raises:
    var spent = BackendError.spent().into_io()
    assert_equal(spent.kind, "AlreadyExists")
    assert_equal(String(spent), "the token id is spent")
    var other = BackendError.of_jti(JtiError.io("/j", _disk())).into_io()
    assert_equal(other.kind, "Other")
    assert_equal(String(other), "/j: disk full")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
