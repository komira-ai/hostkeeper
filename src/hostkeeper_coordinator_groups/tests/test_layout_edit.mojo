# =============================================================================
# test_layout_edit.mojo -- the changes of the layout's name, rows and racks.
# =============================================================================
#
# Ports the tests of crates/hostkeeper-coordinator/src/layout_tests.rs that make changes of the name, the rows and the racks
# (`with_name`, `with_next_row`, `without_row`, `with_rack`, `without_rack`): `the_cluster_name_is_the_short_plain_kind`,
# `the_first_row_and_the_first_rack_of_a_row_are_number_0`, `rows_and_racks_are_numbered_and_a_rack_has_a_height_and_a_row`,
# `a_rack_is_resized_and_moved_between_rows`, `a_row_with_racks_and_a_rack_with_placements_stay`,
# `a_rack_cannot_be_made_shorter_than_what_it_holds` and `the_lists_come_in_the_order_the_page_draws`. The placement-only tests
# (`a_placement_is_within_u_one_to_the_height_of_its_rack`, `placements_of_a_rack_never_share_a_u`,
# `a_subject_is_placed_once_and_a_host_and_an_entry_of_one_id_are_two`) are in test_layout_placements.mojo, the store's in
# test_layout_store.mojo.
#
# Not ported here, the coordinator store's own tests (tests/test_types_layout.mojo, which builds a layout from records)
# hold: `the_layout_holds_at_most_sixty_four_rows_512_racks_and_4096_placements` (`Layout.new(...)`) and
# `records_are_read_as_strictly_as_the_file` (`Layout.of_records`), and, of
# `the_first_row_and_the_first_rack_of_a_row_are_number_0`, its read-back half from records. Not ported anywhere, the files
# backend being Decision D5: the file's bytes of that read-back half (`layout_path`, `encode_file`, `parse_file`) and
# `the_file_reads_back_the_layout_and_a_bad_file_is_refused_by_name`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.layout_types import MAX_HEIGHT_U, MAX_NAME_CHARS

from hostkeeper_coordinator_groups.layout_edit import (
    with_name,
    with_next_row,
    with_rack,
    without_rack,
    without_row,
)
from hostkeeper_coordinator_groups.sled_edit import placement, placements
from hostkeeper_coordinator_groups.testing_layout import (
    host,
    kind_of,
    placed,
    refused_name,
    refused_rack,
    small,
)


# Proves: the cluster's name is 1 to 32 characters of letters, digits, space, `.`, `_` and `-` with no leading or trailing space,
# and a layout may be unnamed.
# Catches: a name the page cannot draw (markup, a long run).
def test_the_cluster_name_is_the_short_plain_kind() raises:
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String(" A"))
    bad.append(String("A "))
    bad.append(String("A/B"))
    bad.append(String("<b>"))
    bad.append(String("x") * (MAX_NAME_CHARS + 1))
    for i in range(len(bad)):
        assert_equal(kind_of(refused_name(Layout(), bad[i])), Int(LayoutError.INVALID))
    var named = with_name(Layout(), String("Lab 1.a_b-c"))
    assert_equal(named.name, "Lab 1.a_b-c")
    assert_false(named.is_empty())
    assert_true(Layout().is_empty())
    assert_equal(kind_of(refused_name(Layout(), String("x") * MAX_NAME_CHARS)), -1)
    assert_equal(Layout().name, "")


# Proves: the first row added to an empty layout is number 0 and the first rack added to a row is number 0, the next of each one
# more, and a row removed leaves the others their numbers.
# Catches: a first row shown as Row 1.
def test_the_first_row_and_the_first_rack_of_a_row_are_number_0() raises:
    var made = with_next_row(Layout())
    assert_equal(made.kept.id, "row-1")
    assert_equal(made.kept.number, 0)
    var rack = with_rack(made.layout, String(), String("row-1"), 10)
    assert_equal(rack.kept.id, "rack-1")
    assert_equal(rack.kept.number, 0)
    var second = with_next_row(rack.layout)
    assert_equal(second.kept.number, 1)
    var other = with_rack(second.layout, String(), String("row-2"), 10)
    assert_equal(other.kept.number, 0)
    var emptied = without_row(without_rack(other.layout, String("rack-1")), String("row-1"))
    # The rack of row-2 stays; row 1 is gone and the next row takes the number after the highest.
    var again = with_next_row(emptied)
    var numbers = again.layout.row_list()
    assert_equal(len(numbers), 2)
    assert_equal(numbers[0].number, 1)
    assert_equal(numbers[1].number, 2)


# Proves: a rack is 1 to 60 U high and stands in a row the layout holds; rows and racks are numbered by the coordinator from 0,
# racks within their row, and a new one takes one more than the highest held, so a removed rack's number is reused only when it
# was the highest.
# Catches: a rack of 0 U, one in a removed row, or two racks that share a number.
def test_rows_and_racks_are_numbered_and_a_rack_has_a_height_and_a_row() raises:
    var held = small()
    assert_equal(kind_of(refused_rack(held, String(), String("row-1"), 0)), Int(LayoutError.INVALID))
    assert_equal(kind_of(refused_rack(held, String(), String("row-1"), MAX_HEIGHT_U + 1)), Int(LayoutError.INVALID))
    assert_equal(kind_of(refused_rack(held, String(), String("row-1"), 1)), -1)
    assert_equal(kind_of(refused_rack(held, String(), String("row-1"), MAX_HEIGHT_U)), -1)
    var unknown = refused_rack(held, String(), String("row-9"), 5)
    assert_equal(kind_of(unknown), Int(LayoutError.UNKNOWN_ROW))
    assert_equal(unknown.value().name, "row-9")
    var second = with_next_row(held)
    assert_equal(second.kept.id, "row-2")
    assert_equal(second.kept.number, 1)
    var rack2 = with_rack(second.layout, String(), String("row-1"), 4)
    assert_equal(rack2.kept.id, "rack-2")
    assert_equal(rack2.kept.number, 1)
    var other = with_rack(rack2.layout, String(), String("row-2"), 4)
    assert_equal(other.kept.id, "rack-3")
    assert_equal(other.kept.number, 0)
    var removed = without_rack(other.layout, String("rack-2"))
    var again = with_rack(removed, String(), String("row-1"), 4)
    assert_equal(again.kept.id, "rack-4")
    assert_equal(again.kept.number, 1)
    assert_equal(kind_of(refused_rack(removed, String("rack-7"), String(), 4)), Int(LayoutError.UNKNOWN_RACK))
    assert_equal(len(removed.row_list()), 2)


# Proves: a rack resized keeps its id and number; a rack moved to another row takes that row's next number and keeps its
# placements; naming no row keeps the row.
# Catches: a resize that makes a new rack, or a move that leaves two racks of one number.
def test_a_rack_is_resized_and_moved_between_rows() raises:
    var held = with_next_row(small()).layout.copy()
    held = with_rack(held, String(), String("row-2"), 5).layout.copy()
    held = placed(held, host("n1"), String("rack-1"), 2, 1)
    var resized = with_rack(held, String("rack-1"), String(), 20)
    assert_equal(resized.kept.id, "rack-1")
    assert_equal(resized.kept.number, 0)
    assert_equal(resized.kept.height_u, 20)
    assert_equal(resized.kept.row, "row-1")
    var moved = with_rack(held, String("rack-1"), String("row-2"), 10)
    assert_equal(moved.kept.row, "row-2")
    assert_equal(moved.kept.number, 1)
    assert_true(Bool(placement(moved.layout, host("n1"))))
    assert_equal(len(resized.layout.rack_list()), 2)


# Proves: a row that holds a rack and a rack that holds a placement are not removed (`IN_USE`), an empty one is, and removing
# what is not held is `UNKNOWN_ROW` or `UNKNOWN_RACK`.
# Catches: a removal that strands racks without a row, or hosts without a rack.
def test_a_row_with_racks_and_a_rack_with_placements_stay() raises:
    var held = small()
    var in_use = Optional[LayoutError]()
    try:
        _ = without_row(held, String("row-1"))
    except e:
        in_use = Optional[LayoutError](e^)
    assert_equal(kind_of(in_use), Int(LayoutError.IN_USE))
    assert_equal(in_use.value().name, "row-1")
    var with_host = placed(held, host("n1"), String("rack-1"), 3, 1)
    var stuck = Optional[LayoutError]()
    try:
        _ = without_rack(with_host, String("rack-1"))
    except e:
        stuck = Optional[LayoutError](e^)
    assert_equal(kind_of(stuck), Int(LayoutError.IN_USE))
    var no_rack = without_rack(held, String("rack-1"))
    var no_row = without_row(no_rack, String("row-1"))
    assert_true(no_row.is_empty())
    var no_such_row = Optional[LayoutError]()
    try:
        _ = without_row(no_row, String("row-1"))
    except e:
        no_such_row = Optional[LayoutError](e^)
    assert_equal(kind_of(no_such_row), Int(LayoutError.UNKNOWN_ROW))
    var no_such_rack = Optional[LayoutError]()
    try:
        _ = without_rack(no_row, String("rack-1"))
    except e:
        no_such_rack = Optional[LayoutError](e^)
    assert_equal(kind_of(no_such_rack), Int(LayoutError.UNKNOWN_RACK))


# Proves: a rack made shorter than a placement it holds is `OUT_OF_RACK`, and a rack made as tall as its placements need is
# accepted.
# Catches: a resize that strands a host above its rack's top.
def test_a_rack_cannot_be_made_shorter_than_what_it_holds() raises:
    var held = placed(small(), host("n1"), String("rack-1"), 7, 2)
    assert_equal(kind_of(refused_rack(held, String("rack-1"), String(), 7)), Int(LayoutError.OUT_OF_RACK))
    assert_equal(kind_of(refused_rack(held, String("rack-1"), String(), 8)), -1)


# Proves: the lists come in the order the page draws: rows by number, racks by row number then rack number, placements by rack
# and lowest U.
# Catches: a floor plan that reshuffles between reads.
def test_the_lists_come_in_the_order_the_page_draws() raises:
    var held = with_next_row(Layout()).layout.copy()
    held = with_next_row(held).layout.copy()
    held = with_rack(held, String(), String("row-2"), 5).layout.copy()
    held = with_rack(held, String(), String("row-1"), 5).layout.copy()
    held = with_rack(held, String(), String("row-1"), 7).layout.copy()
    var racks = held.rack_list()
    assert_equal(len(racks), 3)
    assert_equal(racks[0].row, "row-1")
    assert_equal(racks[0].number, 0)
    assert_equal(racks[1].row, "row-1")
    assert_equal(racks[1].number, 1)
    assert_equal(racks[2].row, "row-2")
    assert_equal(racks[2].number, 0)
    var rows = held.row_list()
    assert_equal(rows[0].number, 0)
    assert_equal(rows[1].number, 1)
    held = placed(held, host("high"), String("rack-2"), 5, 1)
    held = placed(held, host("low"), String("rack-2"), 1, 1)
    var order = placements(held)
    assert_equal(len(order), 2)
    assert_equal(order[0].item.subject.id, "low")
    assert_equal(order[1].item.subject.id, "high")
    assert_equal(held.rows.get(String("row-1")).value().number, 0)
    assert_equal(held.racks.get(String("rack-2")).value().height_u, 5)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
