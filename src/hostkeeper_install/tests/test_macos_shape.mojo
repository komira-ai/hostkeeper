# =============================================================================
# test_macos_shape.mojo -- the shape check of an expanded package.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/shape_tests.rs (all its tests, under the same names). An error is one
# struct with a kind and the Rust `Display` text, which is asserted whole for each kind.
#
# Not ported: nothing.
#
# No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import mkdir_p, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_install._sys import join, rmdir, unlink
from hostkeeper_install.macos_shape import (
    CHOICE_SWITCHES,
    REFUSED_DISTRIBUTION,
    ShapeError,
    check,
)
from hostkeeper_install.macos_xml import XmlError

comptime ID = "com.example.hello"
comptime VERSION = "1.2.0"
comptime REF = '<pkg-ref id="com.example.hello" version="1.2.0">#hello.pkg</pkg-ref>'


def _dir(name: String) raises -> String:
    return scratch(test_tmpdir(), "shape_" + name)


def _info(extra: String) -> String:
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n<pkg-info format-version="2" identifier="'
        + ID
        + '" version="'
        + VERSION
        + '" install-location="/" auth="root">'
        + extra
        + '<payload numberOfFiles="1" installKBytes="0"/></pkg-info>\n'
    )


def _write(dir: String, name: String, text: String) raises:
    write_atomic(dir, name, text.as_bytes())


def _component(dir: String, info: String) raises:
    """A component in `dir`: `PackageInfo`, `Bom` and a `Payload` directory."""
    mkdir_p(join(dir, "Payload"))
    _write(dir, "PackageInfo", info)
    _write(dir, "Bom", "bom")


def _distribution(choice_attrs: String, refs: String) -> String:
    return (
        '<?xml version="1.0"?>\n<installer-gui-script minSpecVersion="1"><choices-outline><line'
        ' choice="default"/></choices-outline><choice id="default" '
        + choice_attrs
        + '><pkg-ref id="'
        + ID
        + '"/></choice>'
        + refs
        + "</installer-gui-script>"
    )


def _product(dir: String, text: String) raises:
    """A product archive with one component `hello.pkg` and the `Distribution` `text`."""
    _component(join(dir, "hello.pkg"), _info(""))
    _write(dir, "Distribution", text)


def _refused(dir: String) raises -> ShapeError:
    try:
        _ = check(dir, ID, VERSION)
    except e:
        return e.copy()
    raise Error("taken: the expansion passed")


def _replace(text: String, old: String, new: String) -> String:
    return String(text.replace(old, new))


# Proves a component package is its own component, with its three entries named. Catches a component found elsewhere.
def test_a_component_package_is_its_own_component() raises:
    var dir = _dir("comp")
    _component(dir, _info(""))
    var found = check(dir, ID, VERSION)
    assert_equal(found.dir, dir)
    assert_equal(found.package_info(), join(dir, "PackageInfo"))
    assert_equal(found.bom(), join(dir, "Bom"))
    assert_equal(found.payload(), join(dir, "Payload"))


# Proves a product archive with one component finds it. Catches the component of a product archive not found.
def test_a_product_archive_with_one_component_finds_it() raises:
    var dir = _dir("prod")
    _product(dir, _distribution('start_selected="true"', REF))
    mkdir_p(join(dir, "Resources"))
    assert_equal(check(dir, ID, VERSION).dir, join(dir, "hello.pkg"))


# Proves a product archive of two components is refused. Catches a product archive of two components installing the second
# unchecked.
def test_a_product_archive_of_two_components_is_refused() raises:
    var dir = _dir("two")
    _product(dir, _distribution("", REF + '<pkg-ref id="com.example.other">#other.pkg</pkg-ref>'))
    _component(join(dir, "other.pkg"), _info(""))
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.components(2))
    assert_equal(String(refusal), "the Distribution names 2 components, not one")


# Proves a Distribution naming no component is refused. Catches a product archive with nothing in it passing.
def test_a_distribution_naming_no_component_is_refused() raises:
    var dir = _dir("none")
    _product(dir, "<installer-gui-script/>")
    assert_true(_refused(dir) == ShapeError.components(0))


# Proves one component at two paths is refused. Catches a component named twice.
def test_one_component_at_two_paths_is_refused() raises:
    var dir = _dir("paths")
    _product(dir, _distribution("", REF + '<pkg-ref id="' + ID + '">#again.pkg</pkg-ref>'))
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.paths(2))
    assert_equal(String(refusal), "the Distribution names the component at 2 paths, not one")


# Proves a component with no path is refused. Catches a component the archive does not locate.
def test_a_component_with_no_path_is_refused() raises:
    var dir = _dir("nopath")
    _product(dir, _distribution("", '<pkg-ref id="' + ID + '"/>'))
    assert_true(_refused(dir) == ShapeError.paths(0))


# Proves the same path named twice is one path. Catches a repeated reference counted as two components.
def test_the_same_path_named_twice_is_one_path() raises:
    var dir = _dir("same")
    _product(dir, _distribution("", REF + REF))
    _ = check(dir, ID, VERSION)


# Proves a percent-escaped path names the decoded directory. Catches a path used undecoded.
def test_a_percent_escaped_path_names_the_decoded_directory() raises:
    var dir = _dir("percent")
    _component(join(dir, "my hello.pkg"), _info(""))
    _write(dir, "Distribution", _distribution("", '<pkg-ref id="' + ID + '">#my%20hello.pkg</pkg-ref>'))
    assert_equal(check(dir, ID, VERSION).dir, join(dir, "my hello.pkg"))


# Proves component paths that are not a plain `#name` are refused. Catches a component path that climbs out of the expansion
# or is not a plain name.
def test_component_paths_that_are_not_a_plain_hash_name_are_refused() raises:
    var paths: List[String] = [
        "hello.pkg",
        "#",
        "#.",
        "#..",
        "#a/b",
        "#a%2Fb",
        "#bad%2",
        "#bad%zz",
        "#bad%ff",
        "#../etc",
    ]
    for path in paths:
        var dir = _dir("badpath")
        _product(dir, _distribution("", '<pkg-ref id="' + ID + '">' + path + "</pkg-ref>"))
        assert_true(_refused(dir) == ShapeError.bad_path(path))
    assert_equal(
        String(ShapeError.bad_path("#x")),
        'the Distribution\'s component path "#x" is not #<name> of a directory beside it',
    )


# Proves a component path with no directory is refused. Catches a path naming nothing.
def test_a_component_path_with_no_directory_is_refused() raises:
    var dir = _dir("nodir")
    _product(dir, _distribution("", '<pkg-ref id="' + ID + '">#gone.pkg</pkg-ref>'))
    assert_true(_refused(dir) == ShapeError.bad_path("#gone.pkg"))


# Proves a choice that is not selected or enabled is refused, for each switch. Catches a choice that is not selected by
# default being installed anyway, or skipped.
def test_a_choice_that_is_not_selected_or_enabled_is_refused() raises:
    for switch in CHOICE_SWITCHES():
        var dir = _dir("choice")
        _product(dir, _distribution(switch + '="false"', REF))
        var refusal = _refused(dir)
        assert_true(refusal == ShapeError.not_selected(switch, "false"))
        assert_equal(String(refusal), "a choice is not selected by default: " + switch + '="false"')


# Proves a choice with every switch true is accepted. Catches a selected choice refused.
def test_a_choice_with_every_switch_true_is_accepted() raises:
    var dir = _dir("choiceok")
    _product(
        dir,
        _distribution('start_selected="true" selected="true" start_enabled="true" enabled="true"', REF),
    )
    _ = check(dir, ID, VERSION)


# Proves a Distribution with a script or a check is refused, for each element. Catches an install-time script of a
# `Distribution` going unnoticed.
def test_a_distribution_with_a_script_or_a_check_is_refused() raises:
    for name in REFUSED_DISTRIBUTION():
        var dir = _dir("script")
        var text = _replace(
            _distribution("", REF), "</installer-gui-script>", "<" + name + ">x</" + name + "></installer-gui-script>"
        )
        _product(dir, text)
        var refusal = _refused(dir)
        assert_true(refusal == ShapeError.refused_element(name))
        assert_equal(String(refusal), "the Distribution has a <" + name + "> element")


# Proves an extra entry in the expansion is refused. Catches a stray file beside the component passing.
def test_an_extra_entry_in_the_expansion_is_refused() raises:
    var dir = _dir("extra")
    _product(dir, _distribution("", REF))
    _write(dir, "Stray", "x")
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.extra("Stray"))
    assert_equal(String(refusal), 'the product archive holds "Stray", beside its one component')


# Proves a script in or beside the component, or in its PackageInfo, is accepted. Catches the package's own scripts refused,
# which `installer` runs at `activate`.
def test_a_script_in_or_beside_the_component_or_its_package_info_is_accepted() raises:
    var beside = _dir("scripts-beside")
    _product(beside, _distribution("", REF))
    mkdir_p(join(beside, "Scripts"))
    var inside = _dir("scripts-in")
    _component(inside, _info(""))
    mkdir_p(join(inside, "Scripts"))
    _ = check(beside, ID, VERSION)
    _ = check(inside, ID, VERSION)
    var names: List[String] = ["preinstall", "postinstall", "preupgrade", "postupgrade"]
    for name in names:
        var dir = _dir("scripts-info")
        _component(dir, _info("<scripts><" + name + ' file="./' + name + '"/></scripts>'))
        _ = check(dir, ID, VERSION)


# Proves a payload-free component with scripts lacks its payload. Catches the scripts reported instead of the missing payload.
def test_a_payload_free_component_with_scripts_lacks_its_payload() raises:
    var dir = _dir("scripts-nopayload")
    _component(dir, _info(""))
    rmdir(join(dir, "Payload"))
    mkdir_p(join(dir, "Scripts"))
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.missing("Payload"))
    assert_equal(String(refusal), "the component has no Payload")


# Proves an entry in the component beside its three is refused. Catches an entry of a component other than its `Bom`,
# `PackageInfo`, `Payload` and `Scripts` passing.
def test_an_entry_in_the_component_beside_its_three_is_refused() raises:
    var dir = _dir("compextra")
    _component(dir, _info(""))
    _write(dir, "Resources", "x")
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.component_extra("Resources"))
    assert_equal(
        String(refusal), 'the component holds "Resources", beside its Bom, PackageInfo, Payload and Scripts'
    )


# Proves the PackageInfo pkgbuild writes is accepted. Catches the empty elements `pkgbuild` writes into every `PackageInfo`
# being refused, which refused every real package.
def test_the_package_info_pkgbuild_writes_is_accepted() raises:
    var dir = _dir("pkgbuild")
    _component(
        dir,
        _info(
            "<bundle-version/><upgrade-bundle/><update-bundle/><atomic-update-bundle/><strict-identifier/><relocate/><scripts/>"
        ),
    )
    _ = check(dir, ID, VERSION)


# Proves a Distribution that is not XML is refused with its reason. Catches an unreadable Distribution passing.
def test_a_distribution_that_is_not_xml_is_refused() raises:
    var dir = _dir("badxml")
    _product(dir, "<!DOCTYPE x><a/>")
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.xml("the Distribution", XmlError.doctype()))
    assert_equal(
        String(refusal), "the Distribution is not XML that can be read: a document type declaration, which is not read"
    )


# Proves a Distribution of bytes that are not text is refused. Catches bytes that are no text read as a Distribution.
def test_a_distribution_that_is_not_utf8_is_refused() raises:
    var dir = _dir("utf")
    _product(dir, "")
    var bytes = List[UInt8]()
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0xFE))
    bytes.extend("<a".as_bytes())
    write_atomic(dir, "Distribution", Span(bytes))
    var refusal = _refused(dir)
    assert_equal(refusal.kind, ShapeError.READ)
    assert_equal(refusal.a, "the Distribution")


# Proves a component missing an entry is refused by name. Catches a missing entry reported as another defect.
def test_a_component_missing_an_entry_is_refused_by_name() raises:
    var names: List[String] = ["PackageInfo", "Bom", "Payload"]
    for missing in names:
        var dir = _dir("missing")
        _component(dir, _info(""))
        if missing == "Payload":
            rmdir(join(dir, missing))
        else:
            unlink(join(dir, missing))
        assert_true(_refused(dir) == ShapeError.missing(missing))


# Proves a payload that is a file is refused. Catches a file standing for the payload directory.
def test_a_payload_that_is_a_file_is_refused() raises:
    var dir = _dir("payfile")
    _component(dir, _info(""))
    rmdir(join(dir, "Payload"))
    _write(dir, "Payload", "x")
    assert_true(_refused(dir) == ShapeError.missing("Payload"))


# Proves a PackageInfo that is not XML is refused with its reason. Catches an unreadable PackageInfo passing.
def test_a_package_info_that_is_not_xml_is_refused() raises:
    var dir = _dir("infoxml")
    _component(dir, "<pkg-info")
    assert_true(_refused(dir) == ShapeError.xml("the PackageInfo", XmlError.unclosed()))


# Proves a PackageInfo whose first element is not pkg-info is refused. Catches another document read as a PackageInfo.
def test_a_package_info_whose_first_element_is_not_pkg_info_is_refused() raises:
    var texts: List[String] = ['<other identifier="x"/>', "", '<?xml version="1.0"?>']
    for text in texts:
        var dir = _dir("noinfo")
        _component(dir, text)
        var refusal = _refused(dir)
        assert_true(refusal == ShapeError.no_pkg_info())
        assert_equal(String(refusal), "the PackageInfo has no <pkg-info> element first")


# Proves an identifier, version or location other than the order's is refused, each with both values. Catches a package of
# another identifier, version or location installed as the order's.
def test_an_identifier_version_or_location_other_than_the_orders_is_refused() raises:
    var dir = _dir("mismatch")
    _component(dir, _replace(_info(""), ID, "com.example.other"))
    var refusal = _refused(dir)
    assert_true(refusal == ShapeError.mismatch("identifier", "com.example.other", ID))
    assert_equal(
        String(refusal), 'the PackageInfo\'s identifier is "com.example.other", not "' + ID + '"'
    )
    dir = _dir("mismatch-version")
    _component(dir, _replace(_info(""), 'version="1.2.0"', 'version="1.2.1"'))
    assert_true(_refused(dir) == ShapeError.mismatch("version", "1.2.1", VERSION))
    dir = _dir("mismatch-location")
    _component(dir, _replace(_info(""), 'install-location="/"', 'install-location="/usr/local"'))
    assert_true(_refused(dir) == ShapeError.mismatch("install-location", "/usr/local", "/"))
    dir = _dir("mismatch-nolocation")
    _component(dir, _replace(_info(""), ' install-location="/"', ""))
    assert_true(_refused(dir) == ShapeError.mismatch("install-location", "", "/"))


# Proves a PackageInfo naming a bundle is refused, alone or in a relocate. Catches a `bundle`, alone or in a `relocate`, that
# lets `installer` write somewhere the `Bom` does not say.
def test_a_package_info_naming_a_bundle_is_refused_alone_or_in_a_relocate() raises:
    var extras: List[String] = ['<bundle id="x"/>', '<relocate><bundle id="x"/></relocate>']
    for extra in extras:
        var dir = _dir("relocate")
        _component(dir, _info(extra))
        var refusal = _refused(dir)
        assert_true(refusal == ShapeError.refused_package_info("bundle"))
        assert_equal(String(refusal), "the PackageInfo has a <bundle> element")


# Proves a product archive's component is checked like a component package. Catches a component of an archive left unchecked.
def test_a_product_archives_component_is_checked_like_a_component_package() raises:
    var dir = _dir("prodinfo")
    _product(dir, _distribution("", REF))
    _write(join(dir, "hello.pkg"), "PackageInfo", _replace(_info(""), VERSION, "9"))
    assert_true(_refused(dir) == ShapeError.mismatch("version", "9", VERSION))


# Proves a Scripts entry does not hide a stray entry, in the component or beside it. Catches a `Scripts` entry changing which
# other defect is reported.
def test_a_scripts_entry_does_not_hide_a_stray_entry() raises:
    var inside = _dir("scripts-and-extra")
    _component(inside, _info(""))
    var beside = _dir("scripts-beside-and-stray")
    _product(beside, _distribution("", REF))
    var names: List[String] = ["Scripts", "Aaa", "Zzz"]
    for name in names:
        mkdir_p(join(inside, name))
        mkdir_p(join(beside, name))
    assert_true(_refused(inside) == ShapeError.component_extra("Aaa"))
    assert_true(_refused(beside) == ShapeError.extra("Aaa"))


# Proves of two stray entries the first by name is reported. Catches which stray entry is reported depending on the
# directory's order.
def test_of_two_stray_entries_the_first_by_name_is_reported() raises:
    var inside = _dir("two-extras")
    _component(inside, _info(""))
    var beside = _dir("two-extras-beside")
    _product(beside, _distribution("", REF))
    var names: List[String] = ["Zzz", "Aaa"]
    for name in names:
        _write(inside, name, "x")
        _write(beside, name, "x")
    assert_true(_refused(inside) == ShapeError.component_extra("Aaa"))
    assert_true(_refused(beside) == ShapeError.extra("Aaa"))


# Proves a component without its PackageInfo is refused. Catches a component with no PackageInfo passing, or reported as
# another defect.
def test_a_component_without_its_package_info_is_refused() raises:
    var dir = _dir("no-info")
    _component(dir, _info(""))
    unlink(join(dir, "PackageInfo"))
    assert_true(_refused(dir) == ShapeError.missing("PackageInfo"))


# Proves a Scripts archive in a product archive's component is accepted, whatever it holds. Catches a component's scripts of
# a product archive refused.
def test_a_script_archive_in_a_product_archives_component_is_accepted() raises:
    var dir = _dir("scripts-product-component")
    _product(dir, _distribution("", REF))
    mkdir_p(join(dir, "hello.pkg/Scripts"))
    _write(join(dir, "hello.pkg/Scripts"), "postinstall", "#!/bin/sh\n")
    _ = check(dir, ID, VERSION)


# Proves a component's Scripts directory is not examined: a directory with a script, an empty one and a file all pass. Catches
# the scripts looked into.
def test_a_components_scripts_directory_is_not_examined() raises:
    var with_script = _dir("scripts-ok")
    _component(with_script, _info(""))
    mkdir_p(join(with_script, "Scripts"))
    _write(join(with_script, "Scripts"), "postinstall", "#!/bin/sh\n")
    assert_equal(check(with_script, ID, VERSION).dir, with_script)
    var empty = _dir("scripts-empty")
    _component(empty, _info(""))
    mkdir_p(join(empty, "Scripts"))
    _ = check(empty, ID, VERSION)
    var file = _dir("scripts-file")
    _component(file, _info(""))
    _write(file, "Scripts", "x")
    _ = check(file, ID, VERSION)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
