# =============================================================================
# test_kernel.mojo -- `--kernel-parameter`: the words accepted at the bounds,
# every refusal by its exact message, a run's parameters checked as a whole
# (count, a name given twice), and the GRUB defaults line they make.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/kernel.rs (a_word_and_its_name_are_read,
# each_word_the_command_line_cannot_carry_is_refused, a_runs_parameters_are_checked_as_a_whole_and_make_one_line).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config import debug_str
from hostkeeper_pxe_seed.kernel import (
    KERNEL_PARAMETERS_FILE,
    KernelParameter,
    KernelParameterError,
    KernelParameters,
    KernelParametersError,
    MAX_KERNEL_PARAMETERS,
)
from hostkeeper_pxe_seed.rig import repeat


def _word(text: String) raises -> KernelParameter:
    """The word `KernelParameter.parse` reads from `text`."""
    return KernelParameter.parse(text)


def _word_error(text: String) raises -> KernelParameterError:
    """The refusal `KernelParameter.parse` gives `text`; raises when it is accepted."""
    try:
        _ = KernelParameter.parse(text)
    except e:
        return e.copy()
    raise Error(String("accepted: ", debug_str(text)))


def test_a_word_and_its_name_are_read() raises:
    """Proves a word is kept as written and its name is the text up to the first `=`. Catches a name cut at the wrong `=`, a value with an `=` refused, or a word changed on the way in."""
    var texts = List[String]()
    var names = List[String]()
    texts.append("fuse.enable_uring=1")
    names.append("fuse.enable_uring")
    texts.append("quiet")
    names.append("quiet")
    texts.append("a-b_c.D9=x=y")
    names.append("a-b_c.D9")
    texts.append("foo=")
    names.append("foo")
    texts.append("rd.lvm_vg=x,y:z/@#%^&*()[]{}<>|;~!?+'")
    names.append("rd.lvm_vg")
    for i in range(len(texts)):
        var parameter = _word(texts[i])
        assert_equal(parameter.as_str(), texts[i])
        assert_equal(parameter.name(), names[i])
    var longest = String("n=", repeat("v", 254))
    assert_equal(_word(longest).as_str(), longest)


def test_each_word_the_command_line_cannot_carry_is_refused() raises:
    """Proves every refusal, by its exact message: an empty word, one over 256 bytes, an empty name, a name with a character outside `A-Za-z0-9._-`, and a word holding a space, a tab, a quote, a backslash, a `$`, a backtick or a byte outside printable ASCII. Catches a word that would end the double-quoted `GRUB_CMDLINE_LINUX` line, expand in the shell GRUB's scripts read it with, or split into two kernel arguments."""
    var e_acute = chr(0xE9)
    var texts = List[String]()
    texts.append(String())
    texts.append(String("n=", repeat("v", 255)))
    texts.append("=1")
    texts.append("a/b=1")
    texts.append("a:b")
    texts.append(String("na", e_acute, "me"))
    texts.append("a b")
    texts.append("a\tb")
    texts.append('a="x"')
    texts.append("a=x\\y")
    texts.append("a=$x")
    texts.append("a=`x`")
    texts.append(String("a=", e_acute))
    texts.append("a=x\n")
    for i in range(len(texts)):
        var refused = _word_error(texts[i])
        assert_true(refused == KernelParameterError(), debug_str(texts[i]))
        assert_equal(
            String(refused),
            "--kernel-parameter is not <name> or <name>=<value>: 1 to 256 printable ASCII characters without a space, a quote, a backslash, a $ or a backtick, and a name of A-Za-z0-9._-",
            debug_str(texts[i]),
        )


def _many(count: Int) raises -> List[KernelParameter]:
    """`count` words of distinct names."""
    var out = List[KernelParameter]()
    for n in range(count):
        out.append(_word(String("p", n, "=1")))
    return out^


def _words_error(words: List[KernelParameter]) raises -> KernelParametersError:
    """The refusal `KernelParameters.new(...)` gives `words`; raises when they are accepted."""
    try:
        _ = KernelParameters.new(words)
    except e:
        return e.copy()
    raise Error("accepted")


def test_a_runs_parameters_are_checked_as_a_whole_and_make_one_line() raises:
    """Proves a run's parameters keep their order in one GRUB defaults line, none and up to the limit are accepted, and over the limit and a name given twice, with or without a value, are refused with their exact messages. Catches words reordered, joined without a space, a line that replaces `GRUB_CMDLINE_LINUX` instead of adding to it, a limit one off, and two values of one name."""
    assert_true(KernelParameters.new(List[KernelParameter]()) == KernelParameters())
    assert_equal(len(KernelParameters().parameters()), 0)
    var three_words = List[KernelParameter]()
    three_words.append(_word("fuse.enable_uring=1"))
    three_words.append(_word("quiet"))
    three_words.append(_word("mitigations=off"))
    var three = KernelParameters.new(three_words)
    assert_equal(
        three.grub_defaults(),
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX fuse.enable_uring=1 quiet mitigations=off"\n',
    )
    var listed = three.parameters()
    assert_equal(len(listed), 3)
    assert_equal(listed[0].as_str(), "fuse.enable_uring=1")
    assert_equal(listed[1].as_str(), "quiet")
    assert_equal(listed[2].as_str(), "mitigations=off")
    var most = KernelParameters.new(_many(MAX_KERNEL_PARAMETERS))
    assert_equal(len(most.parameters()), 32)
    var refused = _words_error(_many(MAX_KERNEL_PARAMETERS + 1))
    assert_true(refused == KernelParametersError.too_many(33))
    assert_equal(String(refused), "--kernel-parameter is given 33 times, over 32")
    var pairs = List[String]()
    pairs.append("a=1")
    pairs.append("a=2")
    pairs.append("a")
    pairs.append("a=1")
    pairs.append("a=1")
    pairs.append("a")
    pairs.append("a")
    pairs.append("a")
    for i in range(4):
        var run = List[KernelParameter]()
        run.append(_word("b"))
        run.append(_word(pairs[2 * i]))
        run.append(_word(pairs[2 * i + 1]))
        assert_equal(
            String(_words_error(run)),
            "--kernel-parameter's name a is given twice",
            String(pairs[2 * i], " ", pairs[2 * i + 1]),
        )
    assert_equal(String(KERNEL_PARAMETERS_FILE), "/etc/default/grub.d/98_hostkeeper_parameters.cfg")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
