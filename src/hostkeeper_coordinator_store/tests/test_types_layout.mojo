# =============================================================================
# test_types_layout.mojo -- the layout read from stored records and judged whole.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/layout_tests.rs (and the file tests of layout/sled_tests.rs)
# that reach `Layout::of_records`, `Layout::build` or the serde form, with the same assertions on the errors' words. The
# Rust tests build a layout with its changes (`with_next_row`, `with_rack`, `with_placement`, ...), which are not
# ported: here each layout is read from records (JSON), which `of_records` judges by the same rules. Skipped, because
# they test logic that is not ported: `the_first_row_and_the_first_rack_of_a_row_are_number_0` (the numbering by
# `with_next_row`/`with_rack`: only its read-back half is kept), `rows_and_racks_are_numbered_and_a_rack_has_a_height_and_a_row`
# (the numbering of new racks: only the height and row rules are kept), `a_rack_is_resized_and_moved_between_rows`,
# `a_row_with_racks_and_a_rack_with_placements_stay` (`without_row`, `without_rack`),
# `a_subject_is_placed_once_and_a_host_and_an_entry_of_one_id_are_two` (the moves of `with_placement`),
# `a_rack_cannot_be_made_shorter_than_what_it_holds` (`with_rack`), `a_store_commits_a_change_before_memory_holds_it` and
# `a_store_over_a_file_survives_a_restart_and_refuses_a_bad_file` (`LayoutStore`). The file's path and bytes
# (`layout_path`, `encode_file`, `parse_file`) are the files backend, which is not ported: `to_json` is the layout
# written whole and `of_records` reads it back.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from json import JsonValue

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout, Record, Records


def rec(key: String, text: String) -> Record:
    """A record of a table; a text that is no JSON is a `null` record, which the test's assertions then fail on."""
    try:
        return Record(key, parse_document(text))
    except:
        return Record(key, JsonValue.null())


def one(key: String, text: String) -> List[Record]:
    var out = List[Record]()
    out.append(rec(key, text))
    return out^


def row1() -> List[Record]:
    """The row `row-1`, number 1."""
    return one("row-1", '{"number": 1}')


def rack1() -> List[Record]:
    """The rack `rack-1` of `row-1`, number 1, 10 U high."""
    return one("rack-1", '{"row": "row-1", "number": 1, "height_u": 10}')


def stored(why: String) -> String:
    return String("layout: ") + why + "; the coordinator does not guess where the hosts stand, so fix or remove the file to start"


def rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def read(
    name: String, rows: List[Record], racks: List[Record], placements: List[Record], extras: Records
) raises LayoutError -> Layout:
    return Layout.of_records("layout", name, rows, racks, placements, extras)


def refusal(
    name: String, rows: List[Record], racks: List[Record], placements: List[Record], extras: Records
) raises -> String:
    """The text of the refusal, or `(accepted)`."""
    try:
        _ = read(name, rows, racks, placements, extras)
    except e:
        return String(e)
    return String("(accepted)")


def members(doc: JsonValue, key: String) raises -> List[Record]:
    """The members of the object `key` of `doc`, as the records of a table."""
    var out = List[Record]()
    for i in range(doc.num_members()):
        if doc.key_at(i) == key:
            var inner = doc.value_at(i)
            for j in range(inner.num_members()):
                out.append(Record(inner.key_at(j), inner.value_at(j)))
    return out^


def round_trip(layout: Layout) raises -> Layout:
    """The layout written whole and read back."""
    var doc = layout.to_json()
    return read(
        layout.name,
        members(doc, "rows"),
        members(doc, "racks"),
        List[Record](),
        Records(members(doc, "devices"), members(doc, "sleds"), members(doc, "sled_items")),
    )


# Proves the cluster's name is 1 to 32 characters of letters, digits, space, `.`, `_` and `-` with no leading or
# trailing space, a layout may be unnamed, and a layout holding nothing is empty. Catches a name the page cannot draw
# (markup, a long run).
def test_the_cluster_name_is_the_short_plain_kind() raises:
    var bad = List[String]()
    bad.append(" A")
    bad.append("A ")
    bad.append("A/B")
    bad.append("<b>")
    bad.append(rep("x", 33))
    bad.append(rep("é", 3))
    for i in range(len(bad)):
        assert_equal(
            refusal(bad[i], List[Record](), List[Record](), List[Record](), Records()),
            stored("the name: 1 to 32 of letters, digits, space, . _ -"),
        )
    var named = read("Lab 1.a_b-c", List[Record](), List[Record](), List[Record](), Records())
    assert_equal(named.name, "Lab 1.a_b-c")
    assert_false(named.is_empty())
    assert_true(Layout().is_empty())
    assert_equal(Layout().name, "")
    _ = read(rep("x", 32), List[Record](), List[Record](), List[Record](), Records())
    var unnamed = read("", List[Record](), List[Record](), List[Record](), Records())
    assert_true(unnamed.is_empty())
    assert_true(unnamed == Layout())


# Proves a stored layout that holds row 0 and rack 0 reads back whole, each row and rack by the id of its key, the
# lists come in the order the page draws (rows by number, racks by row number then rack number) and the layout written
# whole reads back equal. Catches a stored number 0 refused as invalid, a record that loses its id, or a floor plan that
# reshuffles between reads.
def test_a_stored_layout_reads_back_whole_in_the_order_the_page_draws() raises:
    var rows = List[Record]()
    rows.append(rec("row-2", '{"number": 1}'))
    rows.append(rec("row-1", '{"number": 0}'))
    var racks = List[Record]()
    racks.append(rec("rack-1", '{"row": "row-2", "number": 0, "height_u": 5}'))
    racks.append(rec("rack-2", '{"row": "row-1", "number": 1, "height_u": 5}'))
    racks.append(rec("rack-3", '{"row": "row-1", "number": 0, "height_u": 7}'))
    var held = read("Lab", rows, racks, List[Record](), Records())
    var row_numbers = held.row_list()
    assert_equal(len(row_numbers), 2)
    assert_equal(row_numbers[0].id, "row-1")
    assert_equal(row_numbers[0].number, 0)
    assert_equal(row_numbers[1].id, "row-2")
    var order = held.rack_list()
    assert_equal(len(order), 3)
    assert_equal(order[0].id, "rack-3")
    assert_equal(order[1].id, "rack-2")
    assert_equal(order[2].id, "rack-1")
    assert_equal(order[2].height_u, 5)
    assert_equal(held.racks.get("rack-3").value().row, "row-1")
    assert_true(round_trip(held) == held)
    assert_equal(
        write_text(held.to_json()),
        '{"name":"Lab","rows":{"row-1":{"number":0},"row-2":{"number":1}},"racks":{"rack-1":{"row":"row-2","number":0,"height_u":5},'
        '"rack-2":{"row":"row-1","number":1,"height_u":5},"rack-3":{"row":"row-1","number":0,"height_u":7}}}',
    )
    assert_equal(write_text(Layout().to_json()), "{}")


# Proves a row's id is `row-<n>` of one to nine digits and no two rows share a number, a rack's id is `rack-<n>`, a rack
# stands in a row the layout holds, and the racks of one row differ in number while the racks of two rows may share it.
# Catches two racks drawn as one, a rack in no row, or an id the coordinator never makes.
def test_rows_and_racks_have_ids_and_numbers_that_do_not_repeat() raises:
    var rows = List[Record]()
    rows.append(rec("row-1", '{"number": 1}'))
    rows.append(rec("row-2", '{"number": 1}'))
    assert_equal(
        refusal("", rows, List[Record](), List[Record](), Records()), stored('the name "row 1" is taken')
    )
    assert_equal(
        refusal("", one("row-x", '{"number": 1}'), List[Record](), List[Record](), Records()),
        stored("the row row-x: an id is row-<n>"),
    )
    assert_equal(
        refusal("", one("row-1234567890", '{"number": 1}'), List[Record](), List[Record](), Records()),
        stored("the row row-1234567890: an id is row-<n>"),
    )
    _ = read("", one("row-123456789", '{"number": 1}'), List[Record](), List[Record](), Records())
    assert_equal(
        refusal("", one("row-", '{"number": 1}'), List[Record](), List[Record](), Records()),
        stored("the row row-: an id is row-<n>"),
    )
    assert_equal(
        refusal("", row1(), one("rack-x", '{"row": "row-1", "number": 1, "height_u": 5}'), List[Record](), Records()),
        stored("the rack rack-x: an id is rack-<n>"),
    )
    var twins = List[Record]()
    twins.append(rec("rack-1", '{"row": "row-1", "number": 1, "height_u": 5}'))
    twins.append(rec("rack-2", '{"row": "row-1", "number": 1, "height_u": 5}'))
    assert_equal(refusal("", row1(), twins, List[Record](), Records()), stored('the name "rack 1" is taken'))
    var two_rows = List[Record]()
    two_rows.append(rec("row-1", '{"number": 0}'))
    two_rows.append(rec("row-2", '{"number": 1}'))
    var apart = List[Record]()
    apart.append(rec("rack-1", '{"row": "row-1", "number": 0, "height_u": 5}'))
    apart.append(rec("rack-2", '{"row": "row-2", "number": 0, "height_u": 5}'))
    assert_equal(len(read("", two_rows, apart, List[Record](), Records()).racks), 2)
    assert_equal(
        refusal("", row1(), one("rack-1", '{"row": "row-9", "number": 1, "height_u": 5}'), List[Record](), Records()),
        stored("there is no row row-9"),
    )


# Proves a rack is 1 to 60 U high: 1 and 60 are in, 0 and 61 are out and name the rack. Catches a rack of 0 U, or one
# taller than the page draws.
def test_a_rack_is_one_to_sixty_u_high() raises:
    for height in [0, 61]:
        assert_equal(
            refusal(
                "",
                row1(),
                one("rack-1", String('{"row": "row-1", "number": 1, "height_u": ') + String(height) + "}"),
                List[Record](),
                Records(),
            ),
            stored("the rack rack-1: a height is 1 to 60 U"),
        )
    for height in [1, 60]:
        var held = read(
            "",
            row1(),
            one("rack-1", String('{"row": "row-1", "number": 1, "height_u": ') + String(height) + "}"),
            List[Record](),
            Records(),
        )
        assert_equal(held.racks.get("rack-1").value().height_u, UInt32(height))


# Proves a placement of the old kind is within U 1 to the height of its rack: the bottom U, the top U and the whole rack
# are in; U 0 and a height of 0 are invalid; U 11, a height reaching past the top, and a rack the layout lacks are out
# (`OutOfRack` words the sled the placement became, `there is no rack`). Catches an off-by-one at either end of a rack,
# which lets a host hang off its elevation.
def test_a_placement_is_within_u_one_to_the_height_of_its_rack() raises:
    def placement(u: Int, height: Int) -> String:
        return String('{"rack": "rack-1", "u": ') + String(u) + ', "height_u": ' + String(height) + "}"

    for ok in [(1, 1), (10, 1), (1, 10)]:
        var held = read("", row1(), rack1(), one("host:n1", placement(ok[0], ok[1])), Records())
        assert_equal(len(held.sleds), 1)
    for bad in [(0, 1), (1, 0)]:
        assert_equal(
            refusal("", row1(), rack1(), one("host:n1", placement(bad[0], bad[1])), Records()),
            stored("the placement host:n1: a U and a height are 1 or more"),
        )
    for out in [(11, 1), (9, 3), (10, 2)]:
        assert_equal(
            refusal("", row1(), rack1(), one("host:n1", placement(out[0], out[1])), Records()),
            stored("sled-1 is not within U 1 to 10 of rack-1"),
        )
    assert_equal(
        refusal("", row1(), rack1(), one("host:n1", '{"rack": "rack-9", "u": 1, "height_u": 1}'), Records()),
        stored("there is no rack rack-9"),
    )


# Proves two placements of a rack may not share a U: neighbours that touch are accepted, one U of overlap is `Overlap`
# naming the rack and both sleds (the one that sorts first, then the other), and the same U of another rack is free.
# Catches two servers drawn in one slot.
def test_placements_of_a_rack_never_share_a_u() raises:
    var touching = List[Record]()
    touching.append(rec("host:a", '{"rack": "rack-1", "u": 3, "height_u": 2}'))
    touching.append(rec("host:b", '{"rack": "rack-1", "u": 1, "height_u": 2}'))
    assert_equal(len(read("", row1(), rack1(), touching, Records()).sleds), 2)
    var sharing = List[Record]()
    sharing.append(rec("host:a", '{"rack": "rack-1", "u": 3, "height_u": 2}'))
    sharing.append(rec("host:b", '{"rack": "rack-1", "u": 2, "height_u": 2}'))
    assert_equal(
        refusal("", row1(), rack1(), sharing, Records()), stored("sled-1 and sled-2 share a U of rack-1")
    )
    var other_racks = List[Record]()
    other_racks.append(rec("rack-1", '{"row": "row-1", "number": 1, "height_u": 10}'))
    other_racks.append(rec("rack-2", '{"row": "row-1", "number": 2, "height_u": 10}'))
    var same_u = List[Record]()
    same_u.append(rec("host:a", '{"rack": "rack-1", "u": 3, "height_u": 2}'))
    same_u.append(rec("host:b", '{"rack": "rack-2", "u": 3, "height_u": 2}'))
    assert_equal(len(read("", row1(), other_racks, same_u, Records()).sleds), 2)


# Proves a placement's key is `host:<id>` or `inventory:<id>` and its id is 1 to 128 visible ASCII bytes; a host and an
# inventory entry of the same id are two subjects. Catches a key without a kind, another kind, or an id with a space, a
# tab, a non-ASCII byte or 129 bytes.
def test_a_subject_is_a_kind_and_a_visible_id() raises:
    assert_equal(
        refusal("", row1(), rack1(), one("nokind", '{"rack": "rack-1", "u": 1, "height_u": 1}'), Records()),
        stored("the placement nokind: not kind:id"),
    )
    assert_equal(
        refusal("", row1(), rack1(), one("vm:x", '{"rack": "rack-1", "u": 1, "height_u": 1}'), Records()),
        stored("the placement vm:x: the kind is host or inventory"),
    )
    var bad = List[String]()
    bad.append("")
    bad.append("has space")
    bad.append("tab\t")
    bad.append("é")
    bad.append(rep("x", 129))
    for i in range(len(bad)):
        assert_equal(
            refusal(
                "",
                row1(),
                rack1(),
                one(String("host:") + bad[i], '{"rack": "rack-1", "u": 5, "height_u": 1}'),
                Records(),
            ),
            stored(
                String("the placement host:")
                + bad[i]
                + ": an id is 1 to 128 visible ASCII bytes"
            ),
        )
    _ = read("", row1(), rack1(), one(String("host:") + rep("x", 128), '{"rack": "rack-1", "u": 5, "height_u": 1}'), Records())
    var both = List[Record]()
    both.append(rec("host:n1", '{"rack": "rack-1", "u": 2, "height_u": 1}'))
    both.append(rec("inventory:n1", '{"rack": "rack-1", "u": 4, "height_u": 1}'))
    var held = read("", row1(), rack1(), both, Records())
    assert_equal(len(held.sled_items), 2)
    assert_true(held.sled_items.contains("host:n1"))
    assert_true(held.sled_items.contains("inventory:n1"))


# Proves the layout holds at most 64 rows, 512 racks and 4096 placements (64, 512 and 4096 are in, one more is out, and
# the refusal says which). Catches a layout grown without bound by a script.
def test_the_layout_holds_at_most_sixty_four_rows_512_racks_and_4096_placements() raises:
    def rows_of(n: Int) raises -> List[Record]:
        var out = List[Record]()
        for i in range(1, n + 1):
            out.append(rec(String("row-") + String(i), String('{"number": ') + String(i) + "}"))
        return out^

    def racks_of(n: Int) raises -> List[Record]:
        var out = List[Record]()
        for i in range(1, n + 1):
            out.append(
                rec(String("rack-") + String(i), String('{"row": "row-1", "height_u": 2, "number": ') + String(i) + "}")
            )
        return out^

    assert_equal(len(read("", rows_of(64), List[Record](), List[Record](), Records()).rows), 64)
    assert_equal(
        refusal("", rows_of(65), List[Record](), List[Record](), Records()),
        stored("the layout holds at most 64 rows"),
    )
    assert_equal(len(read("", rows_of(1), racks_of(512), List[Record](), Records()).racks), 512)
    assert_equal(
        refusal("", rows_of(1), racks_of(513), List[Record](), Records()),
        stored("the layout holds at most 512 racks"),
    )
    var many = List[Record]()
    for i in range(4097):
        many.append(rec(String("host:h") + String(i), '{"rack": "rack-1", "u": 1, "height_u": 1}'))
    assert_equal(
        refusal("", rows_of(1), racks_of(1), many, Records()),
        stored("the layout holds at most 4096 placements"),
    )
    var items = List[Record]()
    for i in range(4096):
        items.append(rec(String("host:h") + String(i), '{"sled": "sled-1", "slot": 0}'))
    var one_more = List[Record]()
    one_more.append(rec("inventory:z", '{"rack": "rack-1", "u": 1, "height_u": 1}'))
    assert_equal(
        refusal("", rows_of(1), racks_of(1), one_more, Records(List[Record](), List[Record](), items^)),
        stored("the layout holds at most 4096 placements"),
    )


# Proves a layout from before sleds (placements of rack, lowest U and height) is read as one implicit sled of that U and
# height for each, numbered in the order of rack, U and key with the same ids on every read; the subject stands on slot
# 0; what the layout writes next has no `placements` and reads back as the same layout; and a placement outside its
# rack, over another, with a U or a height of 0 or in a rack the layout lacks refuses the start as before. Catches
# placements lost or doubled by the move to sleds, sled ids that change from one start to the next, or a bad old record
# that starts anyway.
def test_placements_from_before_sleds_become_one_slot_sleds() raises:
    var rows = row1()
    var racks = List[Record]()
    racks.append(rec("rack-1", '{"row": "row-1", "number": 1, "height_u": 10}'))
    racks.append(rec("rack-2", '{"row": "row-1", "number": 2, "height_u": 10}'))
    var old = List[Record]()
    old.append(rec("host:z", '{"rack": "rack-2", "u": 3, "height_u": 4}'))
    old.append(rec("inventory:a", '{"rack": "rack-1", "u": 5, "height_u": 2}'))
    old.append(rec("host:n1", '{"rack": "rack-1", "u": 1, "height_u": 1}'))
    var held = read("", rows, racks, old, Records())
    var sleds = held.sled_list()
    assert_equal(len(sleds), 3)
    var expected = List[String]()
    expected.append("sled-1 rack-1 1 1 True")
    expected.append("sled-2 rack-1 5 2 True")
    expected.append("sled-3 rack-2 3 4 True")
    for i in range(3):
        assert_equal(
            sleds[i].id
            + " "
            + sleds[i].rack
            + " "
            + String(sleds[i].u)
            + " "
            + String(sleds[i].height_u)
            + " "
            + String(sleds[i].implicit),
            expected[i],
        )
    var items = held.sled_item_list()
    assert_equal(len(items), 3)
    var want = List[String]()
    want.append("host:n1 sled-1 0")
    want.append("inventory:a sled-2 0")
    want.append("host:z sled-3 0")
    for i in range(3):
        assert_equal(items[i].subject.key() + " " + items[i].sled + " " + String(items[i].slot), want[i])
    assert_true(read("", rows, racks, old, Records()) == held)
    var text = write_text(held.to_json())
    assert_false("placements" in text)
    assert_true('"sled-2":{"rack":"rack-1","u":5,"height_u":2,"implicit":true}' in text)
    assert_true(round_trip(held) == held)

    var tails = List[String]()
    var whys = List[String]()
    tails.append('{"rack": "rack-1", "u": 9, "height_u": 3}')
    whys.append("sled-1 is not within U 1 to 10 of rack-1")
    tails.append('{"rack": "rack-1", "u": 0, "height_u": 1}')
    whys.append("the placement host:a: a U and a height are 1 or more")
    tails.append('{"rack": "rack-1", "u": 1, "height_u": 0}')
    whys.append("the placement host:a: a U and a height are 1 or more")
    tails.append('{"rack": "rack-9", "u": 1, "height_u": 1}')
    whys.append("there is no rack rack-9")
    for i in range(len(tails)):
        assert_equal(refusal("", rows, racks, one("host:a", tails[i]), Records()), stored(whys[i]))
    var over = List[Record]()
    over.append(rec("host:a", '{"rack": "rack-1", "u": 2, "height_u": 3}'))
    over.append(rec("host:b", '{"rack": "rack-1", "u": 4, "height_u": 1}'))
    assert_equal(refusal("", rows, racks, over, Records()), stored("sled-1 and sled-2 share a U of rack-1"))


# Proves the records of a database read through the same rules: a record that is not a row is refused naming the
# table's place and the record with serde's words, a layout that breaks a rule is refused with the rule's words, and
# the devices, sleds and subjects on sleds are read before the rows, racks and placements. Catches a database loaded
# more loosely than a file.
def test_records_are_read_as_strictly_as_the_file() raises:
    var ok = Layout.of_records("database:lab", "Lab", row1(), List[Record](), List[Record](), Records())
    assert_equal(len(ok.rows), 1)
    assert_equal(ok.name, "Lab")
    var refused_1 = False
    try:
        _ = Layout.of_records(
            "database:lab", "", one("row-1", '{"number": "x"}'), List[Record](), List[Record](), Records()
        )
    except e:
        refused_1 = True
        assert_equal(
            String(e),
            'database:lab: the record row-1: invalid type: string "x", expected u32; the coordinator does not guess'
            " where the hosts stand, so fix or remove the file to start",
        )
    assert_true(refused_1)
    assert_equal(
        refusal(
            "",
            row1(),
            one("rack-1", '{"row": "row-2", "number": 1, "height_u": 5}'),
            List[Record](),
            Records(),
        ),
        stored("there is no row row-2"),
    )
    var broken = Records(
        one("net.1", '{"name": 5}'), one("sled-1", '{"rack": 1}'), one("host:a", "{}")
    )
    assert_equal(
        refusal("", one("row-1", "null"), List[Record](), List[Record](), broken),
        stored("the record net.1: invalid type: integer `5`, expected a string"),
    )
    assert_equal(
        refusal("", one("row-1", "null"), List[Record](), List[Record](), Records(List[Record](), broken.sleds.copy(), broken.items.copy())),
        stored("the record sled-1: invalid type: integer `1`, expected a string"),
    )
    assert_equal(
        refusal("", one("row-1", "null"), List[Record](), List[Record](), Records(List[Record](), List[Record](), broken.items.copy())),
        stored("the record host:a: missing field `sled`"),
    )
    assert_equal(
        refusal("", one("row-1", "null"), List[Record](), List[Record](), Records()),
        stored("the record row-1: invalid type: null, expected struct Row"),
    )
    assert_equal(
        refusal("", row1(), one("rack-1", "5"), List[Record](), Records()),
        stored("the record rack-1: invalid type: integer `5`, expected struct Rack"),
    )
    assert_equal(
        refusal("", row1(), rack1(), one("host:a", '{"rack": "rack-1"}'), Records()),
        stored("the record host:a: missing field `u`"),
    )


# Proves a record is read as serde reads a `serde_json::Value`: a member the build does not know is skipped, a record
# written as a sequence reads by position (a short one is `invalid length`, a long one is refused), and a key of two
# records is its later record. Catches a record refused for a member a later build adds.
def test_a_record_skips_unknown_members_reads_a_sequence_and_a_later_record_of_a_key_wins() raises:
    var later = List[Record]()
    later.append(rec("row-1", '{"number": 1, "colour": "red"}'))
    later.append(rec("row-1", "[2]"))
    var held = read("", later, List[Record](), List[Record](), Records())
    assert_equal(len(held.rows), 1)
    assert_equal(held.rows.get("row-1").value().number, 2)
    assert_equal(
        refusal("", one("row-1", "[]"), List[Record](), List[Record](), Records()),
        stored("the record row-1: invalid length 0, expected struct Row with 1 elements"),
    )
    assert_equal(
        refusal("", one("row-1", "[1, 2]"), List[Record](), List[Record](), Records()),
        stored("the record row-1: invalid length 2, expected fewer elements in array"),
    )
    var racks = one("rack-1", '["row-1", 1, 10]')
    assert_equal(read("", row1(), racks, List[Record](), Records()).racks.get("rack-1").value().height_u, 10)


# Proves the layout is written whole as serde writes it: `name`, `rows`, `racks`, `devices`, `sleds`, `sled_items` in
# that order, each record in its field order, each left out when empty; a record written for a table has its members in
# key order. Catches a skip rule that writes an empty part or a member that reorders the stored JSON.
def test_the_layout_is_written_whole_and_each_record_in_key_order() raises:
    var rows = row1()
    var racks = rack1()
    var devices = one(
        "net.1",
        '{"name": "bmc-switch", "role": "bmc", "console_host": "node-1", "console_device": "/dev/ttyUSB0",'
        ' "management_mac": "AA-BB-CC-DD-EE-FF", "notes": " top of the rack "}',
    )
    var sleds = one("sled-1", '{"rack": "rack-1", "u": 5, "height_u": 3, "label": "Studios", "slots": 4}')
    var items = one("host:node-1", '{"sled": "sled-1", "slot": 1}')
    var held = read("Lab", rows, racks, List[Record](), Records(devices^, sleds^, items^))
    assert_equal(
        write_text(held.to_json()),
        '{"name":"Lab","rows":{"row-1":{"number":1}},"racks":{"rack-1":{"row":"row-1","number":1,"height_u":10}},'
        '"devices":{"net.1":{"name":"bmc-switch","role":"bmc","console_host":"node-1","console_device":"/dev/ttyUSB0",'
        '"management_mac":"aa:bb:cc:dd:ee:ff","notes":"top of the rack"}},'
        '"sleds":{"sled-1":{"rack":"rack-1","u":5,"height_u":3,"label":"Studios","slots":4}},'
        '"sled_items":{"host:node-1":{"sled":"sled-1","slot":1}}}',
    )
    assert_true(round_trip(held) == held)
    assert_equal(write_text(held.rows.get("row-1").value().to_json(True)), '{"number":1}')
    assert_equal(
        write_text(held.racks.get("rack-1").value().to_json(True)), '{"height_u":10,"number":1,"row":"row-1"}'
    )
    assert_equal(
        write_text(held.devices.get("net.1").value().to_json(True)),
        '{"console_device":"/dev/ttyUSB0","console_host":"node-1","management_mac":"aa:bb:cc:dd:ee:ff",'
        '"name":"bmc-switch","notes":"top of the rack","role":"bmc"}',
    )
    assert_equal(
        write_text(held.sleds.get("sled-1").value().to_json(True)),
        '{"height_u":3,"label":"Studios","rack":"rack-1","slots":4,"u":5}',
    )
    assert_equal(write_text(held.sled_items.get("host:node-1").value().to_json(True)), '{"sled":"sled-1","slot":1}')
    var list = held.device_list()
    assert_equal(list[0].id, "net.1")
    assert_equal(held.sled_item_list()[0].subject.key(), "host:node-1")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
