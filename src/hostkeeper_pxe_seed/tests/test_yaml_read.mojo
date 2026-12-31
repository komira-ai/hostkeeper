# =============================================================================
# test_yaml_read.mojo -- the reader of the YAML subset the seeds are written in
# (`hostkeeper_pxe_seed.yaml_read`): each construct it reads, with the path and
# the text of each scalar, and each refusal by its whole message. The tests of
# the seeds read a seed back through it, so a reader that read too much or too
# little would pass or fail a seed for nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_pxe_seed.yaml_read import YamlError, YamlScalar, yaml_scalars


def _read(text: String) raises -> String:
    """The scalars of `text`, one `path = value` per line."""
    var out = String()
    var found = yaml_scalars(text)
    for i in range(len(found)):
        out += String(found[i], "\n")
    return out^


def _refused(text: String) raises -> String:
    """The refusal of `text`; raises when it is read."""
    try:
        _ = yaml_scalars(text)
    except e:
        return String(e)
    raise Error(String("read: ", text))


def test_a_mapping_of_scalars_is_read_with_its_paths() raises:
    """Proves plain and double-quoted scalars of a block mapping are read at `.key` paths, with a comment after ` #` dropped from a plain scalar, a `#` kept inside a plain word and inside quotes, and blank and comment lines skipped. Catches a path that loses a key, a comment read as part of a value, and a quoted `#` cut."""
    var text = String(
        "#cloud-config\n",
        "a: 1\n",
        "\n",
        "  # an indented comment\n",
        "b: two words   # a comment\n",
        "c: x#y\n",
        'd: "q # not a comment"  # a comment\n',
        'e: ""\n',
        "f:\n",
        "  g: true\n",
        "  h:\n",
        "    i: -1\n",
        "j: https://example.org:80/x\n",
    )
    assert_equal(
        _read(text),
        ".a = 1\n.b = two words\n.c = x#y\n.d = q # not a comment\n.e = \n.f.g = true\n.f.h.i = -1\n.j = https://example.org:80/x\n",
    )


def test_quoted_scalars_are_unescaped() raises:
    """Proves a double-quoted scalar reads each of the escapes `\\"`, `\\\\`, `\\/`, `\\n`, `\\t` and `\\r`, keeps the text between them and keeps a `:` and a `'` inside. Catches a quoted scalar read as written, a doubled backslash read as one escape too many, and a quote that ends a scalar early."""
    var text = String("a: \"q\\\"b\\\\c\\/d\\ne\\tf\\rg: h'i\"\n")
    assert_equal(_read(text), String(".a = q\"b\\c/d\ne\tf\rg: h'i\n"))


def test_sequences_are_read_at_the_keys_indent_or_deeper() raises:
    """Proves a block sequence is read when it is at the indent of its key or deeper, its items get `[index]` paths, an item that is `key: value` opens a mapping whose other keys are at the column of its first, and an item that is `-` alone takes the lines below it. Catches a sequence taken for a mapping, items numbered from the wrong index, and the second key of an item taken for a key of the mapping above."""
    var text = String(
        "list:\n",
        "- a\n",
        "- \"b c\"\n",
        "deep:\n",
        "    - x\n",
        "    - y: 1\n",
        "      z: 2\n",
        "    -\n",
        "      k: v\n",
        "    - [m, n]\n",
        "after: end\n",
    )
    assert_equal(
        _read(text),
        ".list[0] = a\n.list[1] = b c\n.deep[0] = x\n.deep[1].y = 1\n.deep[1].z = 2\n.deep[2].k = v\n.deep[3][0] = m\n.deep[3][1] = n\n.after = end\n",
    )
    assert_equal(_read("- a\n- b: 1\n"), "[0] = a\n[1].b = 1\n")


def test_a_flow_sequence_is_read_on_one_line() raises:
    """Proves a flow sequence on one line is read with plain and double-quoted items, spaces around items and commas, and a comment after it. Catches an item that keeps its spaces, a quoted comma that splits an item, and a comment read into the last item."""
    var text = String("a: [ x , \"y, z\",--now ,  w]  # done\nb: []\nc: [x, ]\n")
    assert_equal(_read(text), ".a[0] = x\n.a[1] = y, z\n.a[2] = --now\n.a[3] = w\n.c[0] = x\n")


def test_what_the_subset_does_not_hold_is_refused_by_its_line() raises:
    """Proves every document the reader does not model is refused with its line number and its reason: a tab in an indent, a document marker, an empty document, a line that is no `key: value`, an empty key, an empty value, a line indented otherwise than the ones before, a sequence in a sequence item, an escape it does not read, an unclosed quote, text after a scalar, and a scalar that starts as an anchor, an alias, a tag, a block scalar, a single quote, a directive or a flow mapping. Catches a document read some way the seeds' consumers would not read it."""
    var cases = List[String]()
    var errors = List[String]()
    cases.append("a:\n\tb: 1\n")
    errors.append("line 2: a tab in the indentation is not read")
    cases.append("---\na: 1\n")
    errors.append("line 1: a document marker is not read")
    cases.append("a: 1\n--- x\n")
    errors.append("line 2: a document marker is not read")
    cases.append("a: 1\n...\n")
    errors.append("line 2: a document marker is not read")
    cases.append("")
    errors.append("there is no YAML document")
    cases.append("# only a comment\n\n")
    errors.append("there is no YAML document")
    cases.append("just text\n")
    errors.append("line 1: this is neither `key: value` nor an item")
    cases.append(": 1\n")
    errors.append("line 1: a key is empty")
    cases.append("a:\nb: 1\n")
    errors.append("line 1: an empty value is not read")
    cases.append("a:\n")
    errors.append("line 1: an empty value is not read")
    cases.append("a: 1\n  b: 2\n")
    errors.append("line 2: this line is indented otherwise than the lines before it")
    cases.append("  a: 1\nb: 2\n")
    errors.append("line 2: this line is indented otherwise than the lines before it")
    cases.append("- a\n  - b\n")
    errors.append("line 2: this line is indented otherwise than the lines before it")
    cases.append("- - a\n")
    errors.append("line 1: a sequence in a sequence item is not read")
    cases.append("-\n")
    errors.append("line 1: an empty value is not read")
    cases.append('a: "x\\qy"\n')
    errors.append("line 1: the escape \\q is not read")
    cases.append('a: "x\n')
    errors.append("line 1: a double-quoted scalar is not closed on its line")
    cases.append('a: "x\\')
    errors.append("line 1: a double-quoted scalar is not closed on its line")
    cases.append('a: "x" y\n')
    errors.append("line 1: something follows a scalar on its line")
    cases.append('a: "x"#y\n')
    errors.append("line 1: something follows a scalar on its line")
    var starts = String("{&*!|>'%@`")
    for i in range(starts.byte_length()):
        var one = String(starts[byte=i : i + 1])
        cases.append(String("a: ", one, "x\n"))
        errors.append(String("line 1: a scalar starting with ", one, " is not read"))
    cases.append("a: [x\n")
    errors.append("line 1: a flow sequence is not closed on its line")
    cases.append("a: [x, \n")
    errors.append("line 1: a flow sequence is not closed on its line")
    cases.append("a: [[x]]\n")
    errors.append("line 1: a collection inside a flow sequence is not read")
    cases.append("a: [{x: 1}]\n")
    errors.append("line 1: a collection inside a flow sequence is not read")
    cases.append("a: [x,,y]\n")
    errors.append("line 1: an empty item of a flow sequence is not read")
    cases.append('a: ["x" y]\n')
    errors.append("line 1: an item of a flow sequence is not followed by , or ]")
    cases.append("a: [x] y\n")
    errors.append("line 1: something follows a scalar on its line")
    cases.append('a: ["x\n')
    errors.append("line 1: a double-quoted scalar is not closed on its line")
    for i in range(len(cases)):
        assert_equal(_refused(cases[i]), errors[i], cases[i])


def test_the_error_and_the_scalar_write_their_text() raises:
    """Proves a refusal writes its message and a scalar its path and text, and two of either are equal exactly when both fields are. Catches a refusal or a scalar that prints as something else in a failure message, and an equality that ignores a field."""
    assert_equal(String(YamlError("m")), "m")
    assert_equal(String(YamlScalar(".a", "b")), ".a = b")
    assert_equal(YamlError("m"), YamlError("m"))
    assert_equal(YamlError("m") != YamlError("n"), True)
    assert_equal(YamlScalar(".a", "b") == YamlScalar(".a", "b"), True)
    assert_equal(YamlScalar(".a", "b") != YamlScalar(".a", "c"), True)
    assert_equal(YamlScalar(".a", "b") != YamlScalar(".c", "b"), True)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
