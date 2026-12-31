# =============================================================================
# seed.mojo -- a machine's NoCloud seed: the autoinstall `user-data` and the
# `meta-data` (docs/design/network-install.md, section 4, "The seed").
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/src/seed.rs. Each is a pure function of
# its inputs. What the seed holds is exactly this, and nothing else:
#
#   * An offline install: no refresh of the installer, no geoip, and one apt
#     mirror that the boot server never serves (`NO_MIRROR_PATH`), so the
#     installer takes the ISO's own pool (`fallback: offline-install`).
#   * The storage layout `direct` on the one disk `InstallDisk` matches; with
#     extra partitions (`ExtraPartitions`), a storage config in its place on that
#     disk: a GPT table, the EFI system partition, each extra partition in the
#     order given, and root (ext4) over the rest of the disk, each extra one
#     mounted with its options.
#   * An SSH server with password login off.
#   * Two fixed `late-commands`: put the platform's deb into the target, then
#     `dpkg -i` it there. The first is the one line where a network seed and a
#     volume seed differ (`DebSource`): a network install fetches the deb by HTTP
#     from the boot server; an install from a seed volume mounts the volume by its
#     label, read-only, copies the deb from its root, and unmounts it. Every other
#     line of a volume seed is the network seed's for the same machine, the apt
#     mirror that names the boot server's address included.
#   * The installed system's cloud-config: the host name (the record's host id);
#     one account, `operator`, with its password locked, no group of its own name
#     (the system has a group `operator` already), the given SSH keys and sudo;
#     the daemon config at `/etc/hostkeeper/hostkeeper.toml`, owned by root, mode
#     0600, byte for byte (as base64); when the operator gave repository files,
#     each of them first, at `/etc/hostkeeper/repositories/<file name>`, owned by
#     root, mode 0644, byte for byte (as base64), so the entries are there when the
#     daemon's config appears; the datasource list `[ NoCloud, None ]`; and, with a
#     serial console, the kernel's `console=` and an enabled serial getty held at
#     115200 baud by a drop-in, and on a `ttyS<n>` port GRUB's terminal on that
#     port too (docs/design/console-broker.md, section 5.2). These files are the
#     daemon's own (`hostkeeper_config.serial_console`): a daemon whose config
#     names the same port keeps them. With kernel parameters
#     (`KernelParameters`), their own GRUB defaults file
#     (`KERNEL_PARAMETERS_FILE`), after the console's files, which adds them to
#     `GRUB_CMDLINE_LINUX`. One `update-grub` applies both, at the first boot, so
#     both are in force from the second.
#   * `meta-data`: the instance id, from the host id.
#
# Curtin's `reorder_uefi` is left at its default. The record's role is not in the
# seed.
#
# Deviation from the Rust: `SeedInputs` owns copies of its inputs where the Rust
# borrows them, and its optional inputs are `Optional` values.
# =============================================================================

from encoding import base64_encode
from hostkeeper_config.serial_console import GETTY_DROP_IN, GRUB_CONSOLE_FILE
from hostkeeper_pxe_seed._text import slice, tail
from hostkeeper_pxe_seed.inputs import (
    BootServer,
    DaemonConfigText,
    InstallDisk,
    RepositoryFiles,
    SerialConsole,
)
from hostkeeper_pxe_seed.kernel import KERNEL_PARAMETERS_FILE, KernelParameters
from hostkeeper_pxe_seed.keys import AuthorizedKeys
from hostkeeper_pxe_seed.layout import NO_MIRROR_PATH, VOLUME_DEB, VOLUME_LABEL, deb_path
from hostkeeper_pxe_seed.menu import Install
from hostkeeper_pxe_seed.partitions import ExtraPartition, ExtraPartitions

comptime OPERATOR_ACCOUNT = "operator"
"""The name of the installed system's one local account."""

comptime _DEB_IN_TARGET = "/var/tmp/hostkeeper.deb"
"""Where the late-commands put the deb in the target, as the target sees it."""

comptime _VOLUME_MOUNT = "/run/hostkeeper-cidata"
"""Where the late-command of a volume seed mounts the seed volume in the installer's system."""

comptime _DATASOURCE_FILE = "/etc/cloud/cloud.cfg.d/99_hostkeeper.cfg"
"""The cloud-init file of the installed system that pins its datasource list. Its name sorts after the installer's own
`99-installer.cfg` (`_` after `-`), so its list is the one in force whatever the installer's file says."""

comptime _REPOSITORIES_DIR = "/etc/hostkeeper/repositories"
"""Where the installed system keeps its repository entries and keyrings."""

comptime _EFI_SIZE_BYTES = "1073741824"
"""The size of the EFI system partition of a storage config: 1 GiB."""


struct DebSource(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where the first late-command takes the platform's deb from: the one difference between a network seed and a volume
    seed of the same machine."""

    var _index: Int

    comptime BOOT_SERVER = DebSource(0)
    """By HTTP from the boot server (`SeedInputs.server`), at `deb_path`: the seed `pxe serve` serves."""
    comptime VOLUME = DebSource(1)
    """From the root of the seed volume, `VOLUME_DEB` on the volume labelled `VOLUME_LABEL`: the seed `pxe seed-image`
    writes onto that volume."""

    def __init__(out self, index: Int):
        self._index = index

    def __eq__(self, other: Self) -> Bool:
        return self._index == other._index

    def __ne__(self, other: Self) -> Bool:
        return self._index != other._index

    def write_to(self, mut writer: Some[Writer]):
        if self == Self.BOOT_SERVER:
            writer.write("boot server")
        else:
            writer.write("volume")


struct SeedInputs(Copyable, Movable):
    """What a seed is made from."""

    var install: Install
    """The install the machine's menu chose: its record and the platform of the install."""
    var server: BootServer
    """The boot server: its address is the apt mirror's (which it never serves), and with `DebSource.BOOT_SERVER` the deb
    is fetched from it."""
    var deb_source: DebSource
    """Where the deb is taken from."""
    var daemon_config: DaemonConfigText
    """The daemon config the installed system gets."""
    var keys: AuthorizedKeys
    """The operator account's SSH public keys."""
    var install_disk: InstallDisk
    """The disk the installer writes."""
    var serial_console: Optional[SerialConsole]
    """The installed system's serial console, if any."""
    var repositories: Optional[RepositoryFiles]
    """The files of the installed system's `/etc/hostkeeper/repositories/`, if any."""
    var extra_partitions: ExtraPartitions
    """The partitions the installer makes on the install disk beside root; with none, the layout is `direct`."""
    var kernel_parameters: KernelParameters
    """The parameters added to the installed kernel's command line; with none, no file of them is written."""

    def __init__(
        out self,
        install: Install,
        server: BootServer,
        deb_source: DebSource,
        daemon_config: DaemonConfigText,
        keys: AuthorizedKeys,
        install_disk: InstallDisk,
        serial_console: Optional[SerialConsole],
        repositories: Optional[RepositoryFiles],
        extra_partitions: ExtraPartitions,
        kernel_parameters: KernelParameters,
    ):
        self.install = install.copy()
        self.server = server
        self.deb_source = deb_source
        self.daemon_config = daemon_config.copy()
        self.keys = keys.copy()
        self.install_disk = install_disk.copy()
        self.serial_console = serial_console.copy()
        self.repositories = repositories.copy()
        self.extra_partitions = extra_partitions.copy()
        self.kernel_parameters = kernel_parameters.copy()


struct Seed(Copyable, Equatable, Movable):
    """The two files of a NoCloud seed."""

    var user_data: String
    """`user-data`: a cloud-config whose one key is `autoinstall`."""
    var meta_data: String
    """`meta-data`."""

    def __init__(out self, user_data: String, meta_data: String):
        self.user_data = user_data.copy()
        self.meta_data = meta_data.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.user_data == other.user_data and self.meta_data == other.meta_data

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def seed(inputs: SeedInputs) -> Seed:
    """The seed of `inputs`."""
    return Seed(
        _user_data(inputs),
        String("instance-id: hostkeeper-", inputs.install.record().host_id, "\n"),
    )


def _quoted(text: String) -> String:
    """`text` as a YAML double-quoted scalar. Every text a seed quotes is printable ASCII and line feeds, so `"`, `\\`
    and the line feed are the only characters to escape."""
    var out = String('"')
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        var byte = Int(bytes[i])
        if byte == 34 or byte == 92 or byte == 10:
            out += slice(text, start, i)
            if byte == 34:
                out += '\\"'
            elif byte == 92:
                out += "\\\\"
            else:
                out += "\\n"
            start = i + 1
    out += tail(text, start)
    out += '"'
    return out^


def _disk_match(disk: InstallDisk, indent: String) -> String:
    """The lines of a disk's `match`, each indented by `indent`."""
    var key = String("ssd")
    var value = String("true")
    if disk.kind == InstallDisk.SERIAL:
        key = String("serial")
        value = _quoted(disk.glob)
    elif disk.kind == InstallDisk.MODEL:
        key = String("model")
        value = _quoted(disk.glob)
    elif disk.kind == InstallDisk.PATH:
        key = String("path")
        value = _quoted(disk.glob)
    return String(indent, key, ": ", value, "\n", indent, "size: smallest\n")


def _storage(disk: InstallDisk, extra: ExtraPartitions) -> String:
    """The `storage` section, at two spaces: the layout `direct` on the matched disk, or with extra partitions the
    storage config of `_storage_config` in its place."""
    if len(extra.partitions()) == 0:
        return String(
            "  storage:\n    layout:\n      name: direct\n      match:\n", _disk_match(disk, "        ")
        )
    return _storage_config(disk, extra)


def _partition_action(action_id: String, number: Int, size: String, name_lines: String) -> String:
    """One `partition` action of a storage config."""
    return String(
        "      - type: partition\n        id: ",
        action_id,
        "\n        device: disk-install\n        number: ",
        number,
        "\n        size: ",
        size,
        "\n",
        name_lines,
        "        wipe: superblock\n        preserve: false\n",
    )


def _format_action(action_id: String, volume: String, fstype: String) -> String:
    """One `format` action of a storage config."""
    return String(
        "      - type: format\n        id: ",
        action_id,
        "\n        volume: ",
        volume,
        "\n        fstype: ",
        fstype,
        "\n        preserve: false\n",
    )


def _mount_action(action_id: String, device: String, path: String, options: Optional[String]) -> String:
    """One `mount` action of a storage config, with its options when given."""
    var text = String(
        "      - type: mount\n        id: ", action_id, "\n        device: ", device, "\n        path: ", path, "\n"
    )
    if options:
        text += String("        options: ", _quoted(options.value()), "\n")
    return text^


def _mount_order(partitions: List[ExtraPartition]) -> List[Int]:
    """The indices of `partitions` in the order of their mount points (byte order, ties in the order given)."""
    var order = List[Int]()
    for i in range(len(partitions)):
        order.append(i)
    for i in range(1, len(order)):
        var current = order[i]
        var j = i - 1
        while j >= 0 and partitions[current].mount_point() < partitions[order[j]].mount_point():
            order[j + 1] = order[j]
            j -= 1
        order[j + 1] = current
    return order^


def _storage_config(disk: InstallDisk, extra: ExtraPartitions) -> String:
    """The storage config of a disk with extra partitions, in the installer's action form: the disk `disk` matches,
    wiped, with a GPT table; partition 1, the EFI system partition (1 GiB, fat32, the one GRUB is installed to, at
    `/boot/efi`); then each extra partition in the order given, with its GPT label, size and file system; and last
    root, ext4 at `/`, whose size `-1` takes the rest of the disk. The mounts come after every partition: root, the EFI
    system partition, then the extra ones in their mount points' order, so a mount point below another is mounted after
    it; each extra one with its options when given."""
    var text = String(
        "  storage:\n    config:\n      - type: disk\n        id: disk-install\n        match:\n",
        _disk_match(disk, "          "),
        "        ptable: gpt\n        wipe: superblock-recursive\n        preserve: false\n",
    )
    text += _partition_action("part-efi", 1, _EFI_SIZE_BYTES, "        flag: boot\n        grub_device: true\n")
    text += _format_action("format-efi", "part-efi", "fat32")
    var partitions = extra.partitions()
    for index in range(len(partitions)):
        var n = index + 1
        text += _partition_action(
            String("part-extra-", n),
            n + 1,
            String(partitions[index].size_bytes()),
            String("        partition_name: ", _quoted(partitions[index].label()), "\n"),
        )
        text += _format_action(
            String("format-extra-", n),
            String("part-extra-", n),
            partitions[index].filesystem().as_str(),
        )
    text += _partition_action("part-root", len(partitions) + 2, "-1", "")
    text += _format_action("format-root", "part-root", "ext4")
    text += _mount_action("mount-root", "format-root", "/", Optional[String]())
    text += _mount_action("mount-efi", "format-efi", "/boot/efi", Optional[String]())
    var order = _mount_order(partitions)
    for place in range(len(order)):
        var index = order[place]
        var n = index + 1
        text += _mount_action(
            String("mount-extra-", n),
            String("format-extra-", n),
            partitions[index].mount_point(),
            partitions[index].mount_options(),
        )
    return text^


def _deb_command(inputs: SeedInputs) -> String:
    """The first late-command, which puts the platform's deb into the target at `_DEB_IN_TARGET`: fetched from the boot
    server, or copied from the seed volume, which the installer's system mounts read-only by its label and unmounts
    once the deb is copied. Each step runs only once the one before it succeeded, so a volume that is not there fails
    the command, and the install."""
    if inputs.deb_source == DebSource.BOOT_SERVER:
        return String(
            "curl --fail --silent --show-error --output /target",
            _DEB_IN_TARGET,
            " ",
            inputs.server.url(deb_path(inputs.install.platform())),
        )
    return String(
        "mkdir -p ",
        _VOLUME_MOUNT,
        " && mount -o ro /dev/disk/by-label/",
        VOLUME_LABEL,
        " ",
        _VOLUME_MOUNT,
        " && cp ",
        _VOLUME_MOUNT,
        "/",
        VOLUME_DEB,
        " /target",
        _DEB_IN_TARGET,
        " && umount ",
        _VOLUME_MOUNT,
    )


def _file_entry(path: String, permissions: String, content: String) -> String:
    """A `write_files` entry of text content, owned by root."""
    return String(
        "      - path: ",
        path,
        '\n        owner: "root:root"\n        permissions: "',
        permissions,
        '"\n        content: ',
        content,
        "\n",
    )


def _user_data(inputs: SeedInputs) -> String:
    """The `user-data` of `inputs`."""
    var mirror = _quoted(inputs.server.url(NO_MIRROR_PATH))
    var fetch = _quoted(_deb_command(inputs))
    var install = _quoted(String("curtin in-target -- dpkg -i ", _DEB_IN_TARGET))
    var keys = String()
    var key_list = inputs.keys.keys()
    for i in range(len(key_list)):
        keys += String("          - ", _quoted(key_list[i]), "\n")
    var config_text = inputs.daemon_config.as_str()
    var config = base64_encode(Span(config_text.as_bytes()))
    var repositories = String()
    if inputs.repositories:
        var files = inputs.repositories.value().files()
        for i in range(len(files)):
            repositories += String(
                "      - path: ",
                _REPOSITORIES_DIR,
                "/",
                files[i].name,
                '\n        owner: "root:root"\n        permissions: "0644"\n        encoding: b64\n        content: ',
                base64_encode(Span(files[i].bytes)),
                "\n",
            )
    var text = String(
        "#cloud-config\nautoinstall:\n  version: 1\n  refresh-installer:\n    update: false\n  apt:\n    geoip: false\n",
        "    mirror-selection:\n      primary:\n        - uri: ",
        mirror,
        "\n    fallback: offline-install\n",
        _storage(inputs.install_disk, inputs.extra_partitions),
        "  ssh:\n    install-server: true\n    allow-pw: false\n  late-commands:\n    - ",
        fetch,
        "\n    - ",
        install,
        "\n  user-data:\n    hostname: ",
        _quoted(inputs.install.record().host_id.as_str()),
        "\n    users:\n      - name: ",
        OPERATOR_ACCOUNT,
        "\n        lock_passwd: true\n        no_user_group: true\n        shell: /bin/bash\n",
        '        sudo: "ALL=(ALL) NOPASSWD:ALL"\n        ssh_authorized_keys:\n',
        keys,
        "    write_files:\n",
        repositories,
        '      - path: /etc/hostkeeper/hostkeeper.toml\n        owner: "root:root"\n        permissions: "0600"\n',
        "        encoding: b64\n        content: ",
        config,
        "\n",
        _file_entry(_DATASOURCE_FILE, "0644", _quoted("datasource_list: [ NoCloud, None ]\n")),
    )
    var runcmd = String()
    if inputs.serial_console:
        var console = inputs.serial_console.value().copy()
        var port = console.port()
        text += _file_entry(GRUB_CONSOLE_FILE, "0644", _quoted(port.grub_defaults()))
        text += _file_entry(port.getty_drop_in_path(), "0644", _quoted(GETTY_DROP_IN))
        runcmd = String(
            "      - [systemctl, daemon-reload]\n      - [systemctl, enable, --now, serial-getty@",
            console.as_str(),
            ".service]\n",
        )
    var parameters = len(inputs.kernel_parameters.parameters()) > 0
    if parameters:
        text += _file_entry(KERNEL_PARAMETERS_FILE, "0644", _quoted(inputs.kernel_parameters.grub_defaults()))
    if inputs.serial_console or parameters:
        text += "    runcmd:\n      - [update-grub]\n"
        text += runcmd
    return text^
