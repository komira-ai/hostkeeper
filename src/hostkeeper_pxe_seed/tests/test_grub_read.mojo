# =============================================================================
# test_grub_read.mojo -- the reader of GRUB's script language
# (`hostkeeper_pxe_seed.grub_read`) beyond what the menus need: each lexing rule
# and each shape of a command, a word and a block, so a reader that read some
# rule another way would fail here and not let a wrong menu pass.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe_seed.grub_read import Command, GrubError, Part, Script, Word, read


def _spelled(text: String) raises -> List[List[String]]:
    """The words of each command of `text`, with a variable spelled `${name}`."""
    var out = List[List[String]]()
    var script = read(text)
    for i in range(len(script.commands)):
        out.append(script.commands[i].spelled())
    return out^


def _one(text: String, want: List[String]) raises:
    """That `text` is one command of the words `want`."""
    var got = _spelled(text)
    assert_equal(len(got), 1, text)
    assert_equal(len(got[0]), len(want), text)
    for i in range(len(want)):
        assert_equal(got[0][i], want[i], text)


def _words(*items: String) -> List[String]:
    """The words `items`."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def test_an_empty_script_and_a_script_of_comments_have_no_command() raises:
    """Proves a text of nothing, of blank lines, of semicolons and of comments holds no command. Catches an empty command made of a separator."""
    var texts = List[String]()
    texts.append(String())
    texts.append("\n\n")
    texts.append(" ; ;\n")
    texts.append("# a comment\n  # another\n")
    for i in range(len(texts)):
        assert_equal(len(read(texts[i]).commands), 0, texts[i])


def test_the_lexing_rules_of_a_word() raises:
    """Proves a word is split at blanks, `;` and newlines, a command may end without a newline, a `\\` takes the next character, `\\` and a newline join the lines, a quote opens in the middle of a word, `\\` in double quotes escapes only `$`, `\\`, `"` and a newline, and a reserved word is read after the first word. Catches a rule read the way a shell or a regular expression would read it, which GRUB does not."""
    _one("a  b\tc", _words("a", "b", "c"))
    _one("a;", _words("a"))
    _one("x'a b'y", _words("xa by"))
    _one('x"a b"y', _words("xa by"))
    _one("a\\;b", _words("a;b"))
    _one("a\\\nb", _words("ab"))
    _one('"a\\\nb"', _words("ab"))
    _one('"a\\$b\\"c\\\\d\\e"', _words('a$b"c\\d\\e'))
    _one("echo if", _words("echo", "if"))
    _one("echo a#b", _words("echo", "a#b"))
    _one("echo ''", _words("echo", ""))
    _one('echo ""', _words("echo", ""))
    var two = _spelled("a b; c\nd\n")
    assert_equal(len(two), 3)
    assert_equal(len(two[0]), 2)
    assert_equal(two[1][0], "c")
    assert_equal(two[2][0], "d")
    var accents = String("echo caf", chr(0xE9), " ", chr(0x1F600))
    _one(accents, _words("echo", String("caf", chr(0xE9)), String(chr(0x1F600))))


def test_variables_are_kept_as_references() raises:
    """Proves `$name` and `${name}` are references outside single quotes and in double quotes, text and references alternate in a word, and a single quote keeps `$` as text. Catches a variable expanded or lost, which would let a menu that loads the wrong file pass."""
    _one("echo $a ${b}x y${c}", _words("echo", "${a}", "${b}x", "y${c}"))
    _one('echo "$a-${b}"', _words("echo", "${a}-${b}"))
    _one("echo '$a'", _words("echo", "$a"))
    var script = read("echo ${a}b\n")
    var word = script.commands[0].words[1].copy()
    assert_equal(len(word.parts), 2)
    assert_true(word.parts[0] == Part.variable("a"))
    assert_true(word.parts[1] == Part.literal("b"))
    assert_false(Bool(word.text()))
    assert_equal(word.spelled(), "${a}b")
    assert_equal(String(word), "${a}b")
    assert_equal(String(word.parts[0]), "${a}")
    assert_equal(String(word.parts[1]), "b")
    var plain = script.commands[0].words[0].copy()
    assert_equal(plain.text().value(), "echo")
    assert_equal(Word(List[Part]()).text().value(), "")


def test_a_menuentry_takes_its_block_and_other_commands_do_not() raises:
    """Proves a `menuentry` takes the block after its arguments, the block's commands are read as the commands of a script, two blocks are kept apart, a command with no block has none, and `texts` refuses a word that holds a variable. Catches a block lost, two blocks mixed, or a command that holds a variable read as plain text."""
    var script = read('menuentry "a" {\n\texit\n}\nmenuentry "b" {\n\tset x=1\n\tset y=2\n}\nset z\n')
    assert_equal(len(script.commands), 3)
    assert_equal(len(script.blocks), 2)
    var first = script.block_of(script.commands[0])
    var second = script.block_of(script.commands[1])
    assert_equal(len(first.value()), 1)
    assert_equal(len(second.value()), 2)
    assert_equal(second.value()[1].texts()[1], "y=2")
    assert_false(Bool(script.block_of(script.commands[2])))
    assert_true(script.commands[0] == script.commands[0])
    assert_true(script.commands[0] != script.commands[1])
    assert_true(script.commands[2] != Command(script.commands[2].words.copy(), Optional[Int](0)))
    assert_equal(String(script.commands[1]), "menuentry b")
    var nested = read("menuentry a {\nmenuentry b {\nexit\n}\n}\n")
    assert_equal(len(nested.blocks), 2)
    var variable = read("echo $a\n")
    var refused = String()
    try:
        _ = variable.commands[0].texts()
    except e:
        refused = String(e)
    assert_equal(refused, "a word with no variable")
    var braces = read("menuentry a { }\n")
    assert_equal(len(braces.blocks), 1)
    assert_equal(len(braces.blocks[0]), 0)


def test_the_reader_refuses_with_its_message() raises:
    """Proves a refusal writes its message, two refusals are equal when their messages are, and the words `if`, `for` and the others of the reserved set are each refused as the first word. Catches a reserved word read as a plain command, and a refusal that prints as something else."""
    assert_equal(String(GrubError("m")), "m")
    assert_true(GrubError("m") == GrubError("m"))
    assert_true(GrubError("m") != GrubError("n"))
    var reserved = _words("if", "then", "elif", "else", "fi", "for", "in", "do", "done", "while", "until", "function")
    for i in range(len(reserved)):
        var refused = String()
        try:
            _ = read(String(reserved[i], " x\n"))
        except e:
            refused = String(e)
        assert_equal(refused, String('the reserved word "', reserved[i], '" is not read'))
    var metas = _words("|", "&", "<", ">")
    for i in range(len(metas)):
        var refused = String()
        try:
            _ = read(String("a ", metas[i], " b\n"))
        except e:
            refused = String(e)
        assert_equal(refused, String("the metacharacter '", metas[i], "' is not read"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
