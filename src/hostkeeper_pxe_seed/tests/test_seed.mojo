# =============================================================================
# test_seed.mojo -- the seed of a machine, against its goldens by exact
# equality: for each platform, with and without a role, with one SSH key and
# several, for each `--install-disk` form, with a serial console (`ttyS1` with
# GRUB's serial terminal, an Arm `ttyAMA` port without, and the getty held at
# 115200 baud on each), and on a port other than 80 (network-install.md section
# 11, "Seed generator"); with extra partitions and kernel parameters in
# test_seed_extras.mojo. Each user-data is also read back as YAML, and the whole
# list of its keys and values is asserted, so no field beyond the documented ones
# is in a seed.
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/seed.rs (the_seed_of_each_platform_is_its_golden,
# the_seed_holds_exactly_the_documented_fields, a_record_with_a_role_has_the_seed_of_one_without,
# several_keys_are_all_in_the_seed_in_order, each_install_disk_form_is_its_golden,
# the_seed_writes_the_grub_serial_terminal_for_ttyS1, the_grub_serial_unit_is_the_ttys_number_and_a_ttyama_port_has_none,
# the_seed_holds_the_ttyS1_getty_at_115200_baud, the_getty_drop_in_is_the_ports_own_and_absent_without_a_console,
# a_serial_console_sets_the_kernel_console_and_enables_its_getty, a_port_other_than_80_is_in_the_deb_and_mirror_urls,
# a_host_id_that_yaml_reads_as_another_type_is_written_as_text,
# a_disk_glob_with_yaml_special_characters_reads_back_as_written, repository_files_are_written_first_byte_for_byte,
# the_operator_account_makes_no_group_of_its_own_name). The Rust file reads each seed back with saphyr-parser's events;
# these read it back with `hostkeeper_pxe_seed.yaml_read`.
#
# Files read, staged from //crates/hostkeeper-pxe-seed:tests/golden under golden/: meta-data.yaml, user-data-x86_64.yaml,
# user-data-arm64.yaml, user-data-several-keys.yaml, user-data-disk-serial.yaml, user-data-disk-model.yaml,
# user-data-disk-path.yaml, user-data-serial-console.yaml, user-data-serial-console-arm64.yaml, user-data-port-8080.yaml,
# user-data-repositories.yaml.
# =============================================================================

from encoding import base64_decode, base64_encode
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config import debug_str
from hostkeeper_pxe_seed.inputs import InstallDisk, LinuxPlatform, RepositoryFiles, SerialConsole
from hostkeeper_pxe_seed.rig import (
    Build,
    DAEMON_CONFIG,
    files_and_runcmd,
    key_line,
    record,
    repository_files,
    server_on,
    several_keys,
    value_at,
)
from hostkeeper_pxe_seed.yaml_read import YamlScalar, yaml_scalars

comptime _GETTY_DROP_IN = "[Service]\nExecStart=\nExecStart=-/sbin/agetty -o '-p -- \\\\u' 115200 - $TERM\n"
"""The getty drop-in of a seed with a serial console, as the installed system reads it: the stock `ExecStart` cleared,
then agetty at 115200 baud alone, with no `--keep-baud` list to fall back to 9600 from (`\\\\u` is systemd's escape of
agetty's `\\u`)."""


def _golden(name: String) raises -> String:
    """The checked-in golden `name`."""
    with open(String("golden/", name), "r") as f:
        return f.read()


def _add(mut list: List[YamlScalar], path: String, value: String):
    """Adds the scalar `value` at `path` to `list`."""
    list.append(YamlScalar(path, value))


def _expect_scalars(got: List[YamlScalar], want: List[YamlScalar], what: String) raises:
    """That the scalars `got` and `want` are the same, in order."""
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        assert_true(got[i] == want[i], String(what, ": ", got[i], " is not ", want[i]))


def _under(scalars: List[YamlScalar], prefix: String) -> List[YamlScalar]:
    """The scalars of `scalars` whose path starts with `prefix`."""
    var out = List[YamlScalar]()
    for i in range(len(scalars)):
        if scalars[i].path.startswith(prefix):
            out.append(scalars[i].copy())
    return out^


def _value(scalars: List[YamlScalar], path: String) raises -> String:
    """The value of the scalar at `path`; raises when there is none."""
    var found = value_at(scalars, path)
    if not found:
        raise Error(String("no scalar at ", path))
    return found.value()


def _bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _console(port: String) raises -> Optional[SerialConsole]:
    """The serial console `port`."""
    return Optional[SerialConsole](SerialConsole.parse(port))


def test_the_seed_of_each_platform_is_its_golden() raises:
    """Proves the seed of each platform is its golden, `user-data` and `meta-data` byte for byte. Catches a seed whose deb is another platform's, or that differs from its golden in any byte."""
    var names = List[String]()
    names.append("user-data-x86_64.yaml")
    names.append("user-data-arm64.yaml")
    var platforms = LinuxPlatform.ALL()
    for i in range(2):
        var seed = Build(platforms[i]).seed()
        assert_equal(seed.user_data, _golden(names[i]), String(platforms[i]))
        assert_equal(seed.meta_data, _golden("meta-data.yaml"))


def test_the_seed_holds_exactly_the_documented_fields() raises:
    """Proves the whole list of the user-data's keys and values, read back as YAML, is the documented one, and the daemon config is carried byte for byte. Catches a field beyond the documented ones (a token, a mirror, a second account) slipping into a seed, quoting that YAML reads differently from what was meant, and a daemon config that is not carried byte for byte."""
    var seed = Build(LinuxPlatform.ARM64).seed()
    var config = base64_encode(Span(String(DAEMON_CONFIG).as_bytes()))
    var key = key_line("ssh-ed25519", 1, "operator-laptop")
    var expected = List[YamlScalar]()
    _add(expected, ".autoinstall.version", "1")
    _add(expected, ".autoinstall.refresh-installer.update", "false")
    _add(expected, ".autoinstall.apt.geoip", "false")
    _add(expected, ".autoinstall.apt.mirror-selection.primary[0].uri", "http://192.0.2.10/no-mirror/")
    _add(expected, ".autoinstall.apt.fallback", "offline-install")
    _add(expected, ".autoinstall.storage.layout.name", "direct")
    _add(expected, ".autoinstall.storage.layout.match.ssd", "true")
    _add(expected, ".autoinstall.storage.layout.match.size", "smallest")
    _add(expected, ".autoinstall.ssh.install-server", "true")
    _add(expected, ".autoinstall.ssh.allow-pw", "false")
    _add(
        expected,
        ".autoinstall.late-commands[0]",
        "curl --fail --silent --show-error --output /target/var/tmp/hostkeeper.deb http://192.0.2.10/deb/hostkeeper_arm64.deb",
    )
    _add(expected, ".autoinstall.late-commands[1]", "curtin in-target -- dpkg -i /var/tmp/hostkeeper.deb")
    _add(expected, ".autoinstall.user-data.hostname", "node-a")
    _add(expected, ".autoinstall.user-data.users[0].name", "operator")
    _add(expected, ".autoinstall.user-data.users[0].lock_passwd", "true")
    _add(expected, ".autoinstall.user-data.users[0].no_user_group", "true")
    _add(expected, ".autoinstall.user-data.users[0].shell", "/bin/bash")
    _add(expected, ".autoinstall.user-data.users[0].sudo", "ALL=(ALL) NOPASSWD:ALL")
    _add(expected, ".autoinstall.user-data.users[0].ssh_authorized_keys[0]", key)
    _add(expected, ".autoinstall.user-data.write_files[0].path", "/etc/hostkeeper/hostkeeper.toml")
    _add(expected, ".autoinstall.user-data.write_files[0].owner", "root:root")
    _add(expected, ".autoinstall.user-data.write_files[0].permissions", "0600")
    _add(expected, ".autoinstall.user-data.write_files[0].encoding", "b64")
    _add(expected, ".autoinstall.user-data.write_files[0].content", config)
    _add(expected, ".autoinstall.user-data.write_files[1].path", "/etc/cloud/cloud.cfg.d/99_hostkeeper.cfg")
    _add(expected, ".autoinstall.user-data.write_files[1].owner", "root:root")
    _add(expected, ".autoinstall.user-data.write_files[1].permissions", "0644")
    _add(expected, ".autoinstall.user-data.write_files[1].content", "datasource_list: [ NoCloud, None ]\n")
    _expect_scalars(yaml_scalars(seed.user_data), expected, "the user-data")
    assert_true(seed.user_data.startswith("#cloud-config\n"))
    assert_true(base64_decode(config) == _bytes_of(String(DAEMON_CONFIG)))
    var meta = List[YamlScalar]()
    _add(meta, ".instance-id", "hostkeeper-node-a")
    _expect_scalars(yaml_scalars(seed.meta_data), meta, "the meta-data")


def test_a_record_with_a_role_has_the_seed_of_one_without() raises:
    """Proves a record with a role has the same seed as one without. Catches the role reaching the seed, or a record with a role made into another install: the coordinator gives the role at approval, and the seed is the same with or without one."""
    var platforms = LinuxPlatform.ALL()
    for i in range(2):
        var without = Build(platforms[i])
        var with_role = Build(platforms[i])
        with_role.record = record("node-a", Optional[String]("build-farm"), Optional[LinuxPlatform](platforms[i]))
        assert_true(with_role.seed() == without.seed(), String(platforms[i]))


def test_several_keys_are_all_in_the_seed_in_order() raises:
    """Proves several keys are all in the seed, in order, as the golden and as YAML reads them back. Catches keys lost, reordered, or quoted so that a comment with a quote or a backslash breaks the YAML or reads back as other text."""
    var build = Build(LinuxPlatform.X86_64)
    build.keys = several_keys()
    var seed = build.seed()
    assert_equal(seed.user_data, _golden("user-data-several-keys.yaml"))
    var keys = _under(yaml_scalars(seed.user_data), ".autoinstall.user-data.users[0].ssh_authorized_keys[")
    var want = List[YamlScalar]()
    _add(want, ".autoinstall.user-data.users[0].ssh_authorized_keys[0]", key_line("ssh-ed25519", 1, "operator-laptop"))
    _add(
        want,
        ".autoinstall.user-data.users[0].ssh_authorized_keys[1]",
        key_line("ecdsa-sha2-nistp256", 2, 'on-call "pager" key \\ spare'),
    )
    _add(want, ".autoinstall.user-data.users[0].ssh_authorized_keys[2]", key_line("ssh-rsa", 3, ""))
    _expect_scalars(keys, want, "the keys")


def test_each_install_disk_form_is_its_golden() raises:
    """Proves each `--install-disk` form is its golden and its storage match is the one form, then `size: smallest`. Catches an `--install-disk` form written as another, or a match that may pick more than one disk."""
    var flags = List[String]()
    var forms = List[String]()
    var globs = List[String]()
    var names = List[String]()
    flags.append("serial=S4EV*")
    forms.append("serial")
    globs.append("S4EV*")
    names.append("user-data-disk-serial.yaml")
    flags.append("model=Samsung SSD 980*")
    forms.append("model")
    globs.append("Samsung SSD 980*")
    names.append("user-data-disk-model.yaml")
    flags.append("path=/dev/nvme0n1")
    forms.append("path")
    globs.append("/dev/nvme0n1")
    names.append("user-data-disk-path.yaml")
    for i in range(len(flags)):
        var build = Build(LinuxPlatform.X86_64)
        build.disk = InstallDisk.parse(flags[i])
        var user_data = build.seed().user_data
        assert_equal(user_data, _golden(names[i]), flags[i])
        var matched = _under(yaml_scalars(user_data), ".autoinstall.storage.")
        var want = List[YamlScalar]()
        _add(want, ".autoinstall.storage.layout.name", "direct")
        _add(want, String(".autoinstall.storage.layout.match.", forms[i]), globs[i])
        _add(want, ".autoinstall.storage.layout.match.size", "smallest")
        _expect_scalars(matched, want, flags[i])


def _grub_defaults(user_data: String) raises -> String:
    """The GRUB defaults file of a seed: the content of its third `write_files` entry, read back as YAML."""
    return _value(yaml_scalars(user_data), ".autoinstall.user-data.write_files[2].content")


def test_the_seed_writes_the_grub_serial_terminal_for_ttyS1() raises:
    """Proves the seed of the fleet's serial console, COM2 = `ttyS1`, is its golden, with the kernel's `console=` and GRUB's terminal on the console and on serial unit 1 at 115200 baud. Catches a seed that leaves GRUB's output off the serial console, puts it on another unit or speed, or differs from its golden in any byte."""
    var build = Build(LinuxPlatform.X86_64)
    build.console = _console("ttyS1")
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-serial-console.yaml"))
    assert_equal(
        _grub_defaults(user_data),
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=ttyS1,115200n8"\nGRUB_TERMINAL="console serial"\nGRUB_SERIAL_COMMAND="serial --unit=1 --speed=115200"\n',
    )


def test_the_grub_serial_unit_is_the_ttys_number_and_a_ttyama_port_has_none() raises:
    """Proves GRUB's serial unit is the number of the `ttyS` port at each end of its range and with two digits, and a `ttyAMA` port gets the kernel's `console=` alone. Catches a unit fixed at 1 whatever the port, a unit cut to its first digit, or a GRUB serial command written for an Arm port, which has no GRUB unit."""
    var platforms = List[LinuxPlatform]()
    var ports = List[String]()
    var units = List[String]()
    platforms.append(LinuxPlatform.X86_64)
    ports.append("ttyS0")
    units.append("0")
    platforms.append(LinuxPlatform.X86_64)
    ports.append("ttyS10")
    units.append("10")
    platforms.append(LinuxPlatform.X86_64)
    ports.append("ttyS99")
    units.append("99")
    platforms.append(LinuxPlatform.ARM64)
    ports.append("ttyAMA1")
    units.append("")
    platforms.append(LinuxPlatform.ARM64)
    ports.append("ttyAMA12")
    units.append("")
    for i in range(len(ports)):
        var build = Build(platforms[i])
        build.console = _console(ports[i])
        var want = String(
            'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=', ports[i], ',115200n8"\n'
        )
        if units[i].byte_length() > 0:
            want += String(
                'GRUB_TERMINAL="console serial"\nGRUB_SERIAL_COMMAND="serial --unit=', units[i], ' --speed=115200"\n'
            )
        assert_equal(_grub_defaults(build.seed().user_data), want, ports[i])


def test_the_seed_holds_the_ttyS1_getty_at_115200_baud() raises:
    """Proves the seed of `ttyS1` writes the getty's drop-in, which clears the stock `ExecStart` and runs agetty at 115200 baud alone, and reloads systemd before it enables and starts the getty. Catches a getty left on the stock `--keep-baud 115200,57600,38400,9600`, a drop-in that adds a second `ExecStart` without clearing the first, a drop-in for another port's getty or in another directory, a getty enabled before systemd has read its drop-in, or a seed that differs from its golden in any byte."""
    var build = Build(LinuxPlatform.X86_64)
    build.console = _console("ttyS1")
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-serial-console.yaml"))
    var written = files_and_runcmd(user_data)
    var drop_ins = List[String]()
    for i in range(len(written.files)):
        if written.files[i].path.find("serial-getty").or_else(-1) >= 0:
            drop_ins.append(written.files[i].path)
            assert_equal(written.files[i].content, String(_GETTY_DROP_IN))
    assert_equal(len(drop_ins), 1)
    assert_equal(drop_ins[0], "/etc/systemd/system/serial-getty@ttyS1.service.d/99_hostkeeper.conf")
    assert_equal(String(_GETTY_DROP_IN).find("keep-baud").or_else(-1), -1)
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


def test_the_getty_drop_in_is_the_ports_own_and_absent_without_a_console() raises:
    """Proves the drop-in is the getty's of the seed's own port, at each end of the `ttyS` range, with two digits, and on an Arm `ttyAMA` port, and a seed without a serial console writes no drop-in and runs nothing. Catches a drop-in fixed at `ttyS1` whatever the port, one cut to the first digit of the port, one written for `ttyS` ports alone, or a drop-in or a `runcmd` in a seed with no serial console."""
    var platforms = List[LinuxPlatform]()
    var ports = List[String]()
    platforms.append(LinuxPlatform.X86_64)
    ports.append("ttyS0")
    platforms.append(LinuxPlatform.X86_64)
    ports.append("ttyS10")
    platforms.append(LinuxPlatform.X86_64)
    ports.append("ttyS99")
    platforms.append(LinuxPlatform.ARM64)
    ports.append("ttyAMA1")
    platforms.append(LinuxPlatform.ARM64)
    ports.append("ttyAMA12")
    for i in range(len(ports)):
        var build = Build(platforms[i])
        build.console = _console(ports[i])
        var written = files_and_runcmd(build.seed().user_data)
        var last = written.files[len(written.files) - 1].copy()
        assert_equal(
            last.path, String("/etc/systemd/system/serial-getty@", ports[i], ".service.d/99_hostkeeper.conf"), ports[i]
        )
        assert_equal(last.content, String(_GETTY_DROP_IN), ports[i])
        var line = written.runcmd[len(written.runcmd) - 1].copy()
        assert_equal(len(line), 4, ports[i])
        assert_equal(line[0], "systemctl", ports[i])
        assert_equal(line[1], "enable", ports[i])
        assert_equal(line[2], "--now", ports[i])
        assert_equal(line[3], String("serial-getty@", ports[i], ".service"), ports[i])
    var every = LinuxPlatform.ALL()
    for i in range(len(every)):
        var user_data = Build(every[i]).seed().user_data
        var written = files_and_runcmd(user_data)
        assert_equal(len(written.files), 2, String(every[i]))
        assert_equal(len(written.runcmd), 0, String(every[i]))
        assert_equal(user_data.find("serial-getty").or_else(-1), -1, String(every[i]))


def test_a_serial_console_sets_the_kernel_console_and_enables_its_getty() raises:
    """Proves an Arm serial console sets the kernel's `console=` alone in the GRUB defaults, writes the getty's drop-in and enables the getty, as the golden. Catches a serial console that is not the installed kernel's `console=`, or whose getty is not enabled or not held at 115200 baud."""
    var build = Build(LinuxPlatform.ARM64)
    build.console = _console("ttyAMA0")
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-serial-console-arm64.yaml"))
    var all_scalars = yaml_scalars(user_data)
    var added = List[YamlScalar]()
    for i in range(len(all_scalars)):
        var path = all_scalars[i].path
        if (
            path.startswith(".autoinstall.user-data.write_files[2]")
            or path.startswith(".autoinstall.user-data.write_files[3]")
            or path.startswith(".autoinstall.user-data.runcmd")
        ):
            added.append(all_scalars[i].copy())
    var want = List[YamlScalar]()
    _add(want, ".autoinstall.user-data.write_files[2].path", "/etc/default/grub.d/99_hostkeeper.cfg")
    _add(want, ".autoinstall.user-data.write_files[2].owner", "root:root")
    _add(want, ".autoinstall.user-data.write_files[2].permissions", "0644")
    _add(
        want,
        ".autoinstall.user-data.write_files[2].content",
        'GRUB_CMDLINE_LINUX="$GRUB_CMDLINE_LINUX console=tty0 console=ttyAMA0,115200n8"\n',
    )
    _add(
        want,
        ".autoinstall.user-data.write_files[3].path",
        "/etc/systemd/system/serial-getty@ttyAMA0.service.d/99_hostkeeper.conf",
    )
    _add(want, ".autoinstall.user-data.write_files[3].owner", "root:root")
    _add(want, ".autoinstall.user-data.write_files[3].permissions", "0644")
    _add(want, ".autoinstall.user-data.write_files[3].content", String(_GETTY_DROP_IN))
    _add(want, ".autoinstall.user-data.runcmd[0][0]", "update-grub")
    _add(want, ".autoinstall.user-data.runcmd[1][0]", "systemctl")
    _add(want, ".autoinstall.user-data.runcmd[1][1]", "daemon-reload")
    _add(want, ".autoinstall.user-data.runcmd[2][0]", "systemctl")
    _add(want, ".autoinstall.user-data.runcmd[2][1]", "enable")
    _add(want, ".autoinstall.user-data.runcmd[2][2]", "--now")
    _add(want, ".autoinstall.user-data.runcmd[2][3]", "serial-getty@ttyAMA0.service")
    _expect_scalars(added, want, "the console's entries")


def test_a_port_other_than_80_is_in_the_deb_and_mirror_urls() raises:
    """Proves a boot server on port 8080 has its port in the deb and mirror URLs, as the golden. Catches a seed on a boot server's port other than 80 that fetches the deb from port 80, or names a mirror on the internet."""
    var build = Build(LinuxPlatform.X86_64)
    build.server = server_on(8080)
    assert_equal(build.seed().user_data, _golden("user-data-port-8080.yaml"))


def test_a_host_id_that_yaml_reads_as_another_type_is_written_as_text() raises:
    """Proves a host id that YAML 1.1 would read as a boolean, a null, a number or a date is written quoted, so it reads back as the host name as text. Catches a host id that PyYAML, which cloud-init and the installer read the seed with, would read as another type."""
    var ids = List[String]()
    ids.append("on")
    ids.append("no")
    ids.append("yes")
    ids.append("off")
    ids.append("true")
    ids.append("null")
    ids.append("123")
    ids.append("0123")
    ids.append("0x1f")
    ids.append("0b101")
    ids.append("1e3")
    ids.append("2026-11-06")
    for i in range(len(ids)):
        var build = Build(LinuxPlatform.X86_64)
        build.record = record(ids[i], Optional[String](), Optional[LinuxPlatform](LinuxPlatform.X86_64))
        var seed = build.seed()
        assert_true(seed.user_data.find(String('\n    hostname: "', ids[i], '"\n')).or_else(-1) >= 0, ids[i])
        assert_equal(_value(yaml_scalars(seed.user_data), ".autoinstall.user-data.hostname"), ids[i])
        assert_equal(seed.meta_data, String("instance-id: hostkeeper-", ids[i], "\n"))


def test_a_disk_glob_with_yaml_special_characters_reads_back_as_written() raises:
    """Proves a disk glob holding YAML-special characters reads back as written. Catches a disk glob whose `#`, `:`, `$`, `'`, `[`, `&`, `*` or `!` are read as a comment, a mapping, a flow sequence, an anchor, an alias or a tag."""
    var globs = List[String]()
    globs.append("Disk #1: [a]")
    globs.append("$x'y'")
    globs.append("&anchor *alias !tag")
    globs.append("{a, b}")
    globs.append("% @ `x`")
    globs.append("- a")
    globs.append("?x|>")
    for i in range(len(globs)):
        var build = Build(LinuxPlatform.X86_64)
        build.disk = InstallDisk.parse(String("model=", globs[i]))
        var model = _under(yaml_scalars(build.seed().user_data), ".autoinstall.storage.layout.match.model")
        var want = List[YamlScalar]()
        _add(want, ".autoinstall.storage.layout.match.model", globs[i])
        _expect_scalars(model, want, globs[i])


def test_repository_files_are_written_first_byte_for_byte() raises:
    """Proves the repository files are written first, byte for byte, root-owned and mode 0644 at their paths in name order, before the daemon config's own entry, as the golden. Catches repository files that are not written first, not byte for byte, or that disturb the daemon config's own entry."""
    var build = Build(LinuxPlatform.X86_64)
    build.repositories = Optional[RepositoryFiles](repository_files())
    var user_data = build.seed().user_data
    assert_equal(user_data, _golden("user-data-repositories.yaml"))
    var files = _under(yaml_scalars(user_data), ".autoinstall.user-data.write_files[")
    var listed = repository_files().files()
    var previous = String()
    for index in range(len(listed)):
        var at = String(".autoinstall.user-data.write_files[", index, "].")
        var path = _value(files, String(at, "path"))
        assert_equal(path, String("/etc/hostkeeper/repositories/", listed[index].name))
        assert_equal(_value(files, String(at, "owner")), "root:root")
        assert_equal(_value(files, String(at, "permissions")), "0644")
        assert_equal(_value(files, String(at, "encoding")), "b64")
        assert_true(base64_decode(_value(files, String(at, "content"))) == listed[index].bytes)
        assert_true(index == 0 or previous < path, "name order")
        previous = path
    assert_equal(_value(files, ".autoinstall.user-data.write_files[3].path"), "/etc/hostkeeper/hostkeeper.toml")
    # Three files of five fields, the daemon config's five and the datasource file's four.
    assert_equal(len(files), 3 * 5 + 5 + 4)


def test_the_operator_account_makes_no_group_of_its_own_name() raises:
    """Proves every platform's seed asks for no group of the operator account's own name. Catches an account cloud-init cannot create on Ubuntu 26.04: its `useradd` makes a group of the account's own name unless told not to, and the system group `operator` (gid 37) exists in the installed system, so `useradd operator` exits 9, the account is never made, and the host cannot be reached by SSH."""
    var platforms = LinuxPlatform.ALL()
    for i in range(len(platforms)):
        var user_data = yaml_scalars(Build(platforms[i]).seed().user_data)
        assert_equal(_value(user_data, ".autoinstall.user-data.users[0].name"), "operator")
        assert_equal(_value(user_data, ".autoinstall.user-data.users[0].no_user_group"), "true")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
