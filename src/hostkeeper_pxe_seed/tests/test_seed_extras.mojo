# =============================================================================
# test_seed_extras.mojo -- the seed of a node with extra partitions and kernel
# parameters (issue komira-ai/hostkeeper#496; tierstore's fetch-cache-serve.md
# sections 11 and 21.1, and 5.2 item 4): each against its golden by exact
# equality, and read back as YAML, so the storage config the installer reads, the
# GRUB defaults file the first boot writes and the `runcmd` that applies it are
# asserted as values, not only as bytes. Without either input the seed is the
# bytes it was before them.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/seed/extras.rs (extra_partitions_replace_the_direct_layout_with_a_storage_config,
# mounts_are_in_mount_point_order_and_options_only_where_given, the_config_disk_is_the_install_disk,
# a_kernel_parameter_has_its_own_grub_defaults_file_applied_at_first_boot, several_kernel_parameters_are_one_line_in_their_order,
# a_node_with_a_console_partitions_and_a_parameter_is_its_golden, empty_lists_leave_the_seed_as_it_was).
#
# Files read, staged from //crates/hostkeeper-pxe-seed:tests/golden under golden/: user-data-extra-partitions.yaml,
# user-data-kernel-parameters.yaml, user-data-node.yaml, user-data-x86_64.yaml, user-data-arm64.yaml,
# user-data-serial-console.yaml.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_pxe_seed._text import parse_u64, slice, tail
from hostkeeper_pxe_seed.inputs import InstallDisk, LinuxPlatform, SerialConsole
from hostkeeper_pxe_seed.kernel import KERNEL_PARAMETERS_FILE
from hostkeeper_pxe_seed.rig import Build, NODE_PARTITIONS, files_and_runcmd, parameters, partitions
from hostkeeper_pxe_seed.yaml_read import YamlScalar, yaml_scalars

comptime _CONFIG = ".autoinstall.storage.config["


def _golden(name: String) raises -> String:
    """The checked-in golden `name`."""
    with open(String("golden/", name), "r") as f:
        return f.read()


def _config_items(user_data: String) raises -> List[List[YamlScalar]]:
    """The items of the storage config of `user_data`, in order, each as its (key, value) pairs below the item
    (`match.ssd` for a key of its `match`), read back as YAML."""
    var items = List[List[YamlScalar]]()
    var all_scalars = yaml_scalars(user_data)
    for i in range(len(all_scalars)):
        if not all_scalars[i].path.startswith(_CONFIG):
            continue
        var rest = tail(all_scalars[i].path, String(_CONFIG).byte_length())
        var close = rest.find("].").or_else(-1)
        if close < 0:
            raise Error(String("an item's key: ", all_scalars[i].path))
        var index = parse_u64(slice(rest, 0, close))
        if not index:
            raise Error(String("an index: ", all_scalars[i].path))
        if len(items) == Int(index.value()):
            items.append(List[YamlScalar]())
        items[Int(index.value())].append(YamlScalar(tail(rest, close + 2), all_scalars[i].value))
    return items^


def _item(*pairs: String) -> List[YamlScalar]:
    """The item whose keys and values are `pairs`, key first."""
    var out = List[YamlScalar]()
    var i = 0
    while i + 1 < len(pairs):
        out.append(YamlScalar(pairs[i], pairs[i + 1]))
        i += 2
    return out^


def _expect_item(got: List[YamlScalar], want: List[YamlScalar], what: String) raises:
    """That the item `got` is `want`, pair by pair."""
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        assert_true(got[i] == want[i], String(what, ": ", got[i], " is not ", want[i]))


def _field(item: List[YamlScalar], key: String) -> Optional[String]:
    """The value of `key` in `item`, or nothing."""
    for i in range(len(item)):
        if item[i].path == key:
            return Optional[String](item[i].value.copy())
    return Optional[String]()


def _storage_beside_config(user_data: String) raises -> Int:
    """The number of scalars of the storage section of `user_data` that are not of its `config`."""
    var count = 0
    var all_scalars = yaml_scalars(user_data)
    for i in range(len(all_scalars)):
        var path = all_scalars[i].path
        if path.startswith(".autoinstall.storage.") and not path.startswith(_CONFIG):
            count += 1
    return count


def _rest(user_data: String) raises -> List[YamlScalar]:
    """The scalars of `user_data` outside its storage section."""
    var out = List[YamlScalar]()
    var all_scalars = yaml_scalars(user_data)
    for i in range(len(all_scalars)):
        if not all_scalars[i].path.startswith(".autoinstall.storage."):
            out.append(all_scalars[i].copy())
    return out^


def _partition(
    action_id: String, number: String, size: String, extra_key: String, extra_value: String
) -> List[YamlScalar]:
    """The item of a partition, with the one extra pair `extra_key` and `extra_value` after its size when `extra_key`
    is not empty."""
    var out = _item("type", "partition", "id", action_id, "device", "disk-install", "number", number, "size", size)
    if extra_key.byte_length() > 0:
        out.append(YamlScalar(extra_key, extra_value))
    out.append(YamlScalar("wipe", "superblock"))
    out.append(YamlScalar("preserve", "false"))
    return out^


def _format(action_id: String, volume: String, fstype: String) -> List[YamlScalar]:
    """The item of a format."""
    return _item("type", "format", "id", action_id, "volume", volume, "fstype", fstype, "preserve", "false")


def test_extra_partitions_replace_the_direct_layout_with_a_storage_config() raises:
    """Proves tierstore's combined node (the node cache of 220 GiB and the hot tier of 300 GiB, each xfs, mounted `noatime`, on the default disk) has a storage config of, item by item: the smallest SSD wiped with a GPT table; the 1 GiB fat32 EFI system partition GRUB is installed to; the two partitions in the order given, by GPT label, size in bytes and xfs; root, ext4, taking the rest (`-1`), last on the disk; then the mounts, root first, the EFI system partition at `/boot/efi`, and each extra one with `noatime`; the layout `direct` is gone, and nothing else of the seed changes. Catches a size in decimal units, a partition left out or put after root (which would leave it no space), root not last or not filling the disk, a mount at the wrong path or without its options, a layout `direct` left beside the config (which the installer refuses), or a seed that differs from its golden in any byte."""
    var build = Build(LinuxPlatform.X86_64)
    build.partitions = partitions(NODE_PARTITIONS())
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-extra-partitions.yaml"))
    assert_equal(_storage_beside_config(user_data), 0)
    var want = List[List[YamlScalar]]()
    want.append(
        _item(
            "type", "disk", "id", "disk-install", "match.ssd", "true", "match.size", "smallest",
            "ptable", "gpt", "wipe", "superblock-recursive", "preserve", "false",
        )
    )
    var efi = _partition("part-efi", "1", "1073741824", "flag", "boot")
    efi.insert(len(efi) - 2, YamlScalar("grub_device", "true"))
    want.append(efi^)
    want.append(_format("format-efi", "part-efi", "fat32"))
    want.append(_partition("part-extra-1", "2", "236223201280", "partition_name", "tierstore-cache"))
    want.append(_format("format-extra-1", "part-extra-1", "xfs"))
    want.append(_partition("part-extra-2", "3", "322122547200", "partition_name", "tierstore-hot"))
    want.append(_format("format-extra-2", "part-extra-2", "xfs"))
    want.append(_partition("part-root", "4", "-1", "", ""))
    want.append(_format("format-root", "part-root", "ext4"))
    want.append(_item("type", "mount", "id", "mount-root", "device", "format-root", "path", "/"))
    want.append(_item("type", "mount", "id", "mount-efi", "device", "format-efi", "path", "/boot/efi"))
    want.append(
        _item(
            "type", "mount", "id", "mount-extra-1", "device", "format-extra-1",
            "path", "/var/lib/tierstore-cache", "options", "noatime",
        )
    )
    want.append(
        _item(
            "type", "mount", "id", "mount-extra-2", "device", "format-extra-2",
            "path", "/var/lib/ts-hot", "options", "noatime",
        )
    )
    var got = _config_items(user_data)
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        _expect_item(got[i], want[i], String("item ", i))
    # Apart from the storage section, the seed is the one without extra partitions.
    var rest = _rest(user_data)
    var plain = _rest(Build(LinuxPlatform.X86_64).seed().user_data)
    assert_equal(len(rest), len(plain))
    for i in range(len(plain)):
        assert_true(rest[i] == plain[i], String(rest[i]))


def test_mounts_are_in_mount_point_order_and_options_only_where_given() raises:
    """Proves the mounts come in their mount points' order, so a mount point below another is mounted after it whatever order the partitions were given in; the partitions stay in the order given; each mount names its own partition's format; a partition given without mount options is mounted without an `options` key, and an ext4 one is formatted ext4. Catches a child mount made before its parent (the parent's mount would hide it), mounts paired with the wrong partition once they are sorted, or options invented for a partition that gave none."""
    var build = Build(LinuxPlatform.ARM64)
    var given = List[String]()
    given.append("inner:1GiB:xfs:/srv/a/b:noatime")
    given.append("outer:2GiB:ext4:/srv/a")
    build.partitions = partitions(given)
    var items = _config_items(build.seed().user_data)
    var names = List[String]()
    var ids = List[String]()
    for i in range(len(items)):
        var name = _field(items[i], "partition_name")
        if name:
            names.append(name.value())
            ids.append(_field(items[i], "id").value())
    assert_equal(len(names), 2)
    assert_equal(ids[0], "part-extra-1")
    assert_equal(names[0], "inner")
    assert_equal(ids[1], "part-extra-2")
    assert_equal(names[1], "outer")
    # Items 4 and 6 are the formats of the two partitions: the disk, the EFI system partition and its format come first.
    assert_equal(_field(items[4], "volume").value(), "part-extra-1")
    assert_equal(_field(items[4], "fstype").value(), "xfs")
    assert_equal(_field(items[6], "volume").value(), "part-extra-2")
    assert_equal(_field(items[6], "fstype").value(), "ext4")
    var mounts = List[List[YamlScalar]]()
    for i in range(len(items)):
        if len(items[i]) > 0 and items[i][0].value == "mount":
            mounts.append(items[i].copy())
    assert_equal(len(mounts), 4)
    _expect_item(
        mounts[2],
        _item("type", "mount", "id", "mount-extra-2", "device", "format-extra-2", "path", "/srv/a"),
        "the parent",
    )
    _expect_item(
        mounts[3],
        _item(
            "type", "mount", "id", "mount-extra-1", "device", "format-extra-1", "path", "/srv/a/b",
            "options", "noatime",
        ),
        "the child",
    )


def test_the_config_disk_is_the_install_disk() raises:
    """Proves with extra partitions the disk of each `--install-disk` form is the config's disk, matched as the layout `direct` matches it: by that field, the smallest of those it matches. Catches a config that drops `--install-disk` for the default SSD, which would write another disk than the operator named."""
    var flags = List[String]()
    var keys = List[String]()
    var globs = List[String]()
    flags.append("serial=S4EV*")
    keys.append("serial")
    globs.append("S4EV*")
    flags.append("model=Samsung SSD 980*")
    keys.append("model")
    globs.append("Samsung SSD 980*")
    flags.append("path=/dev/nvme0n1")
    keys.append("path")
    globs.append("/dev/nvme0n1")
    for i in range(len(flags)):
        var build = Build(LinuxPlatform.X86_64)
        build.disk = InstallDisk.parse(flags[i])
        build.partitions = partitions(NODE_PARTITIONS())
        var disk = _config_items(build.seed().user_data)[0].copy()
        var first_four = List[YamlScalar]()
        for k in range(4):
            first_four.append(disk[k].copy())
        _expect_item(
            first_four,
            _item(
                "type", "disk", "id", "disk-install", String("match.", keys[i]), globs[i],
                "match.size", "smallest",
            ),
            flags[i],
        )


def test_a_kernel_parameter_has_its_own_grub_defaults_file_applied_at_first_boot() raises:
    """Proves `fuse.enable_uring=1`, the parameter tierstore's FUSE front reads at boot, keeps the layout `direct`, writes the parameter's own GRUB defaults file, root-owned, mode 0644, whose one line adds the word to `GRUB_CMDLINE_LINUX`, and runs `update-grub` once at the first boot, with no serial console file and no getty. Catches a parameter written into the serial console's file (which the daemon rewrites to the console's bytes alone), a line that replaces `GRUB_CMDLINE_LINUX` and drops what the image set, a file never applied, or a seed that differs from its golden in any byte."""
    var build = Build(LinuxPlatform.X86_64)
    var words = List[String]()
    words.append("fuse.enable_uring=1")
    build.parameters = parameters(words)
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-kernel-parameters.yaml"))
    var written = files_and_runcmd(user_data)
    assert_equal(len(written.files), 3)
    assert_equal(written.files[0].path, "/etc/hostkeeper/hostkeeper.toml")
    assert_equal(written.files[1].path, "/etc/cloud/cloud.cfg.d/99_hostkeeper.cfg")
    assert_equal(written.files[2].path, String(KERNEL_PARAMETERS_FILE))
    var line = 'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX fuse.enable_uring=1"\n'
    assert_equal(written.files[2].content, line)
    assert_equal(len(written.runcmd), 1)
    assert_equal(len(written.runcmd[0]), 1)
    assert_equal(written.runcmd[0][0], "update-grub")
    var fields = List[YamlScalar]()
    var all_scalars = yaml_scalars(user_data)
    for i in range(len(all_scalars)):
        if all_scalars[i].path.startswith(".autoinstall.user-data.write_files[2]."):
            fields.append(all_scalars[i].copy())
    _expect_item(
        fields,
        _item(
            ".autoinstall.user-data.write_files[2].path", String(KERNEL_PARAMETERS_FILE),
            ".autoinstall.user-data.write_files[2].owner", "root:root",
            ".autoinstall.user-data.write_files[2].permissions", "0644",
            ".autoinstall.user-data.write_files[2].content", line,
        ),
        "the parameters' file",
    )
    assert_true(user_data.find("\n    layout:\n      name: direct\n").or_else(-1) >= 0)


def test_several_kernel_parameters_are_one_line_in_their_order() raises:
    """Proves several parameters are one line, in the order given, read back as YAML the way the shell reads the file: words separated by one space, and characters YAML and the shell treat as special (`#`, `:`, `'`, `;`, `|`, `&`) kept as written. Catches words reordered or joined, and a word YAML reads as a comment or a mapping."""
    var build = Build(LinuxPlatform.ARM64)
    var words = List[String]()
    words.append("fuse.enable_uring=1")
    words.append("quiet")
    words.append("x=a#b:c'd;e|f&g")
    build.parameters = parameters(words)
    var written = files_and_runcmd(build.seed().user_data)
    var last = written.files[len(written.files) - 1].copy()
    assert_equal(last.path, String(KERNEL_PARAMETERS_FILE))
    assert_equal(last.content, "GRUB_CMDLINE_LINUX=\"$GRUB_CMDLINE_LINUX fuse.enable_uring=1 quiet x=a#b:c'd;e|f&g\"\n")


def test_a_node_with_a_console_partitions_and_a_parameter_is_its_golden() raises:
    """Proves the combined node as a farm installs it (the `--install-disk` of its serial, the serial console `ttyS1`, both partitions and `fuse.enable_uring=1`) is its golden: the parameter's file comes after the console's two, and one `update-grub` applies both before the getty is reloaded and enabled. Catches a second `update-grub`, a console's `runcmd` lost when a parameter is given, the console's file holding the parameter, or a seed that differs from its golden in any byte."""
    var build = Build(LinuxPlatform.X86_64)
    build.disk = InstallDisk.parse("serial=S4EV*")
    build.console = Optional[SerialConsole](SerialConsole.parse("ttyS1"))
    build.partitions = partitions(NODE_PARTITIONS())
    var words = List[String]()
    words.append("fuse.enable_uring=1")
    build.parameters = parameters(words)
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-node.yaml"))
    var written = files_and_runcmd(user_data)
    assert_equal(len(written.files), 5)
    assert_equal(written.files[0].path, "/etc/hostkeeper/hostkeeper.toml")
    assert_equal(written.files[1].path, "/etc/cloud/cloud.cfg.d/99_hostkeeper.cfg")
    assert_equal(written.files[2].path, "/etc/default/grub.d/99_hostkeeper.cfg")
    assert_equal(written.files[3].path, "/etc/systemd/system/serial-getty@ttyS1.service.d/99_hostkeeper.conf")
    assert_equal(written.files[4].path, String(KERNEL_PARAMETERS_FILE))
    assert_equal(written.files[2].content.find("fuse").or_else(-1), -1, written.files[2].content)
    assert_equal(len(written.runcmd), 3)
    assert_equal(len(written.runcmd[0]), 1)
    assert_equal(written.runcmd[0][0], "update-grub")
    assert_equal(len(written.runcmd[1]), 2)
    assert_equal(written.runcmd[1][0], "systemctl")
    assert_equal(written.runcmd[1][1], "daemon-reload")
    assert_equal(len(written.runcmd[2]), 4)
    assert_equal(written.runcmd[2][0], "systemctl")
    assert_equal(written.runcmd[2][1], "enable")
    assert_equal(written.runcmd[2][2], "--now")
    assert_equal(written.runcmd[2][3], "serial-getty@ttyS1.service")


def test_empty_lists_leave_the_seed_as_it_was() raises:
    """Proves no extra partition and no kernel parameter, given as empty lists, is the seed of each platform's golden, with and without a serial console: the layout `direct`, and nothing added. Catches an empty list that still writes a storage config, an empty GRUB defaults file, or a `runcmd` in a seed with no console."""
    var platforms = List[LinuxPlatform]()
    var consoles = List[String]()
    var goldens = List[String]()
    platforms.append(LinuxPlatform.X86_64)
    consoles.append(String())
    goldens.append("user-data-x86_64.yaml")
    platforms.append(LinuxPlatform.ARM64)
    consoles.append(String())
    goldens.append("user-data-arm64.yaml")
    platforms.append(LinuxPlatform.X86_64)
    consoles.append("ttyS1")
    goldens.append("user-data-serial-console.yaml")
    for i in range(len(platforms)):
        var build = Build(platforms[i])
        if consoles[i].byte_length() > 0:
            build.console = Optional[SerialConsole](SerialConsole.parse(consoles[i]))
        build.partitions = partitions(List[String]())
        build.parameters = parameters(List[String]())
        assert_equal(build.seed().user_data, _golden(goldens[i]), String(platforms[i], " ", consoles[i]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
