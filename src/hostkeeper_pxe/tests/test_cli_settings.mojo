# =============================================================================
# test_cli_settings.mojo -- `serve --settings <file>`: the file's `[serve]` table expanded into the flags of `serve`, after the
# command line's.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/cli_tests.rs (serve_reads_its_flags_from_the_settings_file,
# serve_refuses_a_settings_file_it_cannot_trust, serve_reads_repositories_from_the_settings_file,
# serve_reads_extra_partitions_and_kernel_parameters_from_the_settings_file).
#
# Where this differs from the Rust: the serve double keeps a copy of the flags it is given, which the test reads afterwards;
# the settings file is the hook kit's (`Setup`), a router-mode table with the flags `serve` needs.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_pxe_packets.dhcp import Mode
from hostkeeper_steps._sys import read_text

from hostkeeper_pxe.cli_kit import Recording, host_of, run_with
from hostkeeper_pxe.hook_kit import Setup, strings


def _with(text: String, extra: String) -> String:
    """The settings `text` with the lines `extra` at the end of its `[serve]` table."""
    return text.replace("[prepare]", String(extra, "\n[prepare]"))


def test_serve_reads_its_flags_from_the_settings_file() raises:
    """Proves that `serve --settings <file>` reads the `[serve]` table as flags after the command line's: the file may hold
    every flag, the command line adds `--dir`, `--settings=<file>` is the same, a `[prepare]` table in the file is accepted,
    and a flag given in both the line and the file is refused by the parser (exit 2). Catches a settings file read but not
    obeyed, and a flag in two places silently taking one."""
    var setup = Setup.new("serve-settings")
    var settings = setup.settings.copy()
    var host = host_of(setup.owner)
    var record = Recording()
    var first = run_with(
        strings("serve", "--notify-systemd", "--settings", settings, "--dir", "/var/lib/pxe/current"), record, host
    )
    assert_equal(first.status, 0, String(first))
    assert_equal(first.out, "")
    assert_equal(first.err, "")
    var second = run_with(strings("serve", String("--settings=", settings), "--dir", "d"), record, host)
    assert_equal(second.status, 0, String(second))
    assert_equal(record.calls(), 2)
    var a = record.flags(0)
    assert_true(a.mode == Mode.ROUTER)
    assert_equal(String(a.address), "192.0.2.10")
    assert_equal(a.user_id, UInt32(65534))
    assert_equal(a.dir, "/var/lib/pxe/current")
    assert_equal(a.settings.value(), settings)
    assert_true(a.notify_systemd)
    var b = record.flags(1)
    assert_true(b.mode == Mode.ROUTER)
    assert_equal(String(b.address), "192.0.2.10")
    assert_equal(b.user_id, UInt32(65534))
    assert_equal(b.dir, "d")
    assert_equal(b.settings.value(), settings)
    assert_false(b.notify_systemd)
    var unreached = Recording.unreached()
    for twice in [
        strings("serve", "--settings", settings, "--mode", "proxy", "--dir", "d"),
        strings("serve", "--settings", settings, "--dir", "d", "--user-id", "1"),
    ]:
        var ran = run_with(twice, unreached, host)
        assert_equal(ran.status, 2, String(" ").join(twice))
        assert_equal(ran.out, "")
        assert_true("cannot be used multiple times" in ran.err, ran.err)
    var bare = run_with(strings("serve", "--dir", "d", "--settings"), unreached, host)
    assert_equal(bare.status, 2, bare.err)
    var stray = run_with(strings("update-hook", "verify", "--params", "p", "--settings", settings), unreached, host)
    assert_equal(stray.status, 2, stray.err)
    assert_equal(stray.err, 'pxe update-hook: unexpected argument "--settings"\n')
    assert_equal(unreached.calls(), 0)


def test_serve_refuses_a_settings_file_it_cannot_trust() raises:
    """Proves that a settings file that cannot be read, is not the owner's, or is not a settings file refuses the `serve` with
    one line `pxe serve: <path>: <why>` and exit 1, and that `serve` is not reached. Catches a serve that starts on settings
    anyone could have written."""
    var setup = Setup.new("serve-bad-settings")
    var settings = setup.settings.copy()
    var unreached = Recording.unreached()
    var other = host_of(setup.owner + 1)
    var ran = run_with(strings("serve", "--settings", settings, "--dir", "d"), unreached, other)
    assert_equal(ran.status, 1)
    assert_equal(ran.out, "")
    assert_true(ran.err.startswith(String("pxe serve: ", settings, ": ")), ran.err)
    var host = host_of(setup.owner)
    setup.write_settings("[prepare]\n")
    var empty = run_with(strings("serve", "--settings", settings, "--dir", "d"), unreached, host)
    assert_equal(empty.status, 1)
    assert_equal(empty.err, String("pxe serve: ", settings, ": there is no [serve] table\n"))
    assert_equal(unreached.calls(), 0)


def test_serve_reads_repositories_from_the_settings_file() raises:
    """Proves that a `[serve]` key `repositories` is main's `--repositories` flag: the directory of the installed hosts'
    repository entries, given once in the settings file, reaches `serve`. Catches a settings file whose `repositories` is
    dropped or refused as an unknown flag."""
    var setup = Setup.new("serve-repositories")
    var settings = setup.settings.copy()
    var text = read_text(settings)
    setup.write_settings(text.replace("[prepare]", 'repositories = "/etc/pxe/repositories"\n[prepare]'))
    var host = host_of(setup.owner)
    var record = Recording()
    var ran = run_with(strings("serve", "--settings", settings, "--dir", "d"), record, host)
    assert_equal(ran.status, 0, String(ran))
    assert_equal(ran.err, "")
    assert_equal(record.calls(), 1)
    assert_equal(record.flags(0).repositories.value(), "/etc/pxe/repositories")


def test_serve_reads_extra_partitions_and_kernel_parameters_from_the_settings_file() raises:
    """Proves that the `[serve]` keys `extra-partition` and `kernel-parameter` are main's repeatable flags: each array reaches
    `serve` as its values in the file's order, and a value the grammar refuses stops the command line with the grammar's
    message and exit 2, before `serve` is reached. Catches a settings file whose arrays are dropped, cut to their last element
    or reordered (the partitions' order is their order on the disk), and a refused value that reaches the seed."""
    var setup = Setup.new("serve-extras")
    var settings = setup.settings.copy()
    var text = read_text(settings)

    setup.write_settings(
        _with(
            text,
            'extra-partition = ["tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime",'
            ' "tierstore-hot:300GiB:xfs:/var/lib/ts-hot"]\nkernel-parameter = ["fuse.enable_uring=1", "quiet"]'
        )
    )
    var host = host_of(setup.owner)
    var record = Recording()
    var args = strings("serve", "--settings", settings, "--dir", "d")
    var ran = run_with(args, record, host)
    assert_equal(ran.status, 0, String(ran))
    assert_equal(ran.err, "")
    var flags = record.flags(0)
    assert_equal(len(flags.extra_partition), 2)
    assert_equal(flags.extra_partition[0].label(), "tierstore-cache")
    assert_equal(flags.extra_partition[0].mount_point(), "/var/lib/tierstore-cache")
    assert_equal(flags.extra_partition[1].label(), "tierstore-hot")
    assert_equal(flags.extra_partition[1].mount_point(), "/var/lib/ts-hot")
    assert_equal(len(flags.kernel_parameter), 2)
    assert_equal(flags.kernel_parameter[0].as_str(), "fuse.enable_uring=1")
    assert_equal(flags.kernel_parameter[1].as_str(), "quiet")
    var unreached = Recording.unreached()
    setup.write_settings(_with(text, 'extra-partition = "cache:220GB:xfs:/var/lib/cache"'))
    var size = run_with(args, unreached, host)
    assert_equal(size.status, 2)
    assert_equal(size.out, "")
    assert_true(
        "--extra-partition's size is not <n>MiB or <n>GiB, with n from 1 and no leading 0" in size.err, size.err
    )
    setup.write_settings(_with(text, 'kernel-parameter = "a=$(reboot)"'))
    var word = run_with(args, unreached, host)
    assert_equal(word.status, 2)
    assert_equal(word.out, "")
    assert_true("--kernel-parameter is not <name> or <name>=<value>" in word.err, word.err)
    assert_equal(unreached.calls(), 0)


def test_the_flag_of_the_settings_file_given_twice_is_refused() raises:
    """Proves that a command line naming `--settings` twice, once in each spelling (`--settings=<path>` and `--settings
    <path>`), is refused as a usage error (exit 2, the flag cannot be used multiple times) before any file is read or any
    step runs. Catches a settings file taken from one of two flags without a word, and one read twice."""
    var setup = Setup.new("serve-settings-twice")
    var settings = setup.settings.copy()
    var host = host_of(setup.owner)
    var record = Recording()
    var ran = run_with(
        strings("serve", "--settings=/nowhere.toml", "--settings", settings, "--dir", "d"), record, host
    )
    assert_equal(ran.status, 2, String(ran))
    assert_true("cannot be used multiple times" in ran.err, ran.err)
    assert_equal(record.calls(), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
