# =============================================================================
# test_macos_xml.mojo -- the reader of the little XML a `.pkg` holds.
# =============================================================================
#
# The port of crates/hostkeeper-install/src/macos_pkg/xml_tests.rs (all its tests, under the same names, less the private
# `start_tag` one, which is `a_start_tag_whose_value_has_no_closing_quote_is_refused` here through `elements`). An error
# is one struct with a kind, and the text of every one is asserted whole.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.macos_xml import Element, XmlError, elements, start_tag


def _one(text: String) raises XmlError -> Element:
    var found = elements(text)
    if len(found) != 1:
        raise XmlError.entity("expected one element, found " + String(len(found)))
    return found[0].copy()


def _refused(text: String) raises -> XmlError:
    try:
        _ = elements(text)
    except e:
        return e.copy()
    raise Error("taken: " + text + " was read")


# Proves the elements come in document order, each with the text that follows its start tag up to the next tag. Catches
# elements read out of order or text attached to the wrong element.
def test_elements_come_in_document_order_with_their_text() raises:
    var found = elements("<a>one<b/> <c>two</c></a>")
    assert_equal(len(found), 3)
    assert_equal(found[0].name, "a")
    assert_equal(found[0].text, "one")
    assert_equal(found[1].name, "b")
    assert_equal(found[1].text, "")
    assert_equal(found[2].name, "c")
    assert_equal(found[2].text, "two")


# Proves attributes with either quote are read, spaces around `=` allowed, and an absent one is none. Catches a quote kind
# or a spaced `=` refused.
def test_attributes_with_either_quote_are_read() raises:
    var e = _one("<pkg-info a=\"1\" b='two' c = \"3\" />")
    assert_equal(e.name, "pkg-info")
    assert_equal(e.attribute("a").value(), "1")
    assert_equal(e.attribute("b").value(), "two")
    assert_equal(e.attribute("c").value(), "3")
    assert_false(Bool(e.attribute("d")))


# Proves a value may hold the other quote kind. Catches a value cut at the wrong quote.
def test_a_value_may_hold_the_other_quote_kind() raises:
    var e = _one("<a x=\"it's\" y='say \"hi\"'/>")
    assert_equal(e.attribute("x").value(), "it's")
    assert_equal(e.attribute("y").value(), "say \"hi\"")


# Proves a `>` inside a quoted value does not end the tag. Catches a `>` inside a quoted value ending the tag early.
def test_a_greater_than_inside_a_quoted_value_does_not_end_the_tag() raises:
    var e = _one("<a x=\"1 > 0\" y='>'>text</a>")
    assert_equal(e.attribute("x").value(), "1 > 0")
    assert_equal(e.attribute("y").value(), ">")
    assert_equal(e.text, "text")


# Proves the five entities and the decimal and hexadecimal character references are resolved in values and in text. Catches
# an entity left in the text or a reference decoded to the wrong character.
def test_entities_and_character_references_are_resolved_in_values_and_text() raises:
    var e = _one("<a x=\"&amp;&lt;&gt;&quot;&apos;&#65;&#x42;\">&lt;t&gt; &#x263A;</a>")
    assert_equal(e.attribute("x").value(), "&<>\"'AB")
    assert_equal(e.text, "<t> \u263A")


# Proves comments, processing instructions and end tags are skipped. Catches a comment's `<` read as a tag.
def test_comments_processing_instructions_and_end_tags_are_skipped() raises:
    var found = elements("<?xml version=\"1.0\"?><!-- <not a=\"tag\"> --><a><!-- c --></a><?pi x?>")
    assert_equal(len(found), 1)
    assert_equal(found[0].name, "a")


# Proves CDATA is text of the element before it. Catches CDATA read as markup.
def test_cdata_is_text_of_the_element_before_it() raises:
    var e = _one("<a>x<![CDATA[ <raw> & ]]></a>")
    assert_equal(e.text, "x<raw> &")


# Proves CDATA before any element is dropped. Catches a crash on a CDATA with no element.
def test_cdata_before_any_element_is_dropped() raises:
    assert_equal(len(elements("<![CDATA[x]]>")), 0)


# Proves text with no tag has no element. Catches text read as an element.
def test_text_with_no_tag_has_no_element() raises:
    assert_equal(len(elements("just text")), 0)


# Proves a DOCTYPE is refused. Catches a DOCTYPE (a place for entity tricks) read as if it were absent.
def test_a_doctype_is_refused() raises:
    assert_true(_refused("<!DOCTYPE a [<!ENTITY e \"x\">]><a/>") == XmlError.doctype())


# Proves an unclosed tag, comment, CDATA, instruction or quote is refused as unclosed. Catches a document cut short read as
# whole.
def test_an_unclosed_tag_comment_cdata_or_instruction_is_refused() raises:
    var texts: List[String] = ["<a b=\"1\"", "<a><!-- x", "<a><![CDATA[x", "<?xml", "<a x=\">"]
    for text in texts:
        assert_true(_refused(text) == XmlError.unclosed())


# Proves a tag with no name is refused. Catches an empty name read as an element.
def test_a_tag_with_no_name_is_refused() raises:
    assert_true(_refused("<  />") == XmlError.no_name())
    assert_true(_refused("<>") == XmlError.no_name())


# Proves each malformed attribute form is refused naming the element. Catches a malformed attribute skipped, so the document
# reads as holding less.
def test_bad_attribute_forms_are_refused() raises:
    var texts: List[String] = ["<a x>", "<a x=1>", "<a ='1'>", "<a x y='1'>", "<a x=>"]
    for text in texts:
        assert_true(_refused(text) == XmlError.bad_attribute("a"))


# Proves an attribute named twice is refused. Catches the second value silently winning.
def test_an_attribute_named_twice_is_refused() raises:
    assert_true(_refused("<a x='1' x='2'/>") == XmlError.double_attribute("a", "x"))


# Proves an unknown entity or a bad reference is refused, naming it. Catches an entity read as text.
def test_an_unknown_entity_or_a_bad_reference_is_refused() raises:
    assert_true(_refused("<a>&nbsp;</a>") == XmlError.entity("nbsp"))
    assert_true(_refused("<a x='&foo;'/>") == XmlError.entity("foo"))
    assert_true(_refused("<a>&#xZZ;</a>") == XmlError.entity("#xZZ"))
    assert_true(_refused("<a>&#abc;</a>") == XmlError.entity("#abc"))
    assert_true(_refused("<a>&#xD800;</a>") == XmlError.entity("#xD800"))
    assert_true(_refused("<a>&#;</a>") == XmlError.entity("#"))


# Proves an ampersand with no semicolon is refused with the rest as the name. Catches a bare ampersand passed through.
def test_an_ampersand_with_no_semicolon_is_refused() raises:
    assert_true(_refused("<a>a & b</a>") == XmlError.entity(" b"))


# Proves every error reads as its sentence. Catches a changed report text.
def test_every_error_reads_as_a_sentence() raises:
    assert_equal(String(XmlError.unclosed()), "a tag is not closed")
    assert_equal(String(XmlError.no_name()), "a tag has no name")
    assert_equal(String(XmlError.bad_attribute("a")), "an attribute of <a> is not name=\"value\"")
    assert_equal(String(XmlError.double_attribute("a", "x")), "<a> names the attribute x twice")
    assert_equal(String(XmlError.entity("foo")), "an entity \"foo\" that is not one of XML's own")
    assert_equal(String(XmlError.doctype()), "a document type declaration, which is not read")


# Proves a start tag whose value has no closing quote is refused as a bad attribute. Catches a value whose closing quote is
# missing read as running to the end of the tag.
def test_a_start_tag_whose_value_has_no_closing_quote_is_refused() raises:
    var refusal = XmlError.doctype()
    var refused = False
    try:
        _ = start_tag("a x=\"1")
    except e:
        refusal = e.copy()
        refused = True
    assert_true(refused)
    assert_true(refusal == XmlError.bad_attribute("a"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
