# hostkeeper_pxe_seed

What a bare machine boots into when `pxe` installs it, in Mojo: the port of `crates/hostkeeper-pxe-seed`, in the order of
the steps of [the design page](../../docs/design/mojo-hostkeeper.md) (step H27). It is a pure package: it reads no clock,
opens no socket and reads no file. It holds the fixed `grub.cfg`, the install and local-disk menus of a MAC and the choice
between them, the NoCloud seed of a machine (its `user-data` and `meta-data`), the values both are made from, each checked
once when it is made, and the paths a menu and a seed name.

Modules, each header naming its Rust file:

- `layout.mojo`: `MENU_DIR`, `NO_MIRROR_PATH`, `VOLUME_LABEL`, `VOLUME_DEB` and the paths `kernel_path`, `initrd_path`,
  `iso_path`, `deb_path` and `seed_dir` (`layout.rs`).
- `inputs.mojo`: `LinuxPlatform`, `BootServer`, `IsoName`, `InstallDisk`, `SerialConsole`, `DaemonConfigText`,
  `RepositoryFiles` and the `Record` a menu and a seed need of an inventory record (`inputs.rs`).
- `keys.mojo`: `AuthorizedKeys` (`keys.rs`); `partitions.mojo`: `ExtraPartition` and `ExtraPartitions`
  (`partitions.rs`); `kernel.mojo`: `KernelParameter` and `KernelParameters` (`kernel.rs`).
- `menu.mojo`: `GRUB_CFG`, `Mode`, `MenuRequest`, `MenuChoice`, `Install` and `install_menu` (`menu.rs`).
- `seed.mojo`: `DebSource`, `SeedInputs`, `Seed` and `seed` (`seed.rs`).
- What the tests stand on, shipped in the library as the other packages' fakes are: `rig.mojo` (the fixtures of the Rust
  tests' `support` module), `yaml_read.mojo` (a reader of the YAML subset the seeds are written in, in place of the
  `saphyr-parser` the Rust tests read a seed with) and `grub_read.mojo` (the reader of GRUB's script language,
  `tests/support/grub.rs`); `_text.mojo` is Rust's `str` helpers.

Not ported: nothing of the crate; the Rust crate's `include_str!` of the goldens becomes a read of the golden directory the
tests are given (`test_data`), and every golden is compared byte for byte.

## Examples

The menu of a MAC is chosen from the answer set: a MAC of it whose platform GRUB agrees with gets the install menu, and any
other gets the local disk, with the reason a log line holds:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.menu import MenuRequest, Mode
from hostkeeper_pxe_seed.rig import AlwaysIn, NODE_MAC, record

var node = record("node-a", Optional[String](), Optional[LinuxPlatform](LinuxPlatform.X86_64))
var answers = AlwaysIn(node)
var request = MenuRequest.parse(String("grub/hostkeeper/x86_64/", NODE_MAC))
var choice = request.value().choose(Mode.ROUTER, answers)
assert_true(choice.is_install())
assert_equal(String(choice), String("install linux-x86_64 on ", NODE_MAC, " as host node-a"))
var elsewhere = MenuRequest.parse(String("grub/hostkeeper/arm64/", NODE_MAC))
var other = elsewhere.value().choose(Mode.ROUTER, answers)
assert_equal(
    String(other),
    String("local disk: ", NODE_MAC, ": the record of host node-a is linux-x86_64, and GRUB states linux-arm64"),
)
```

An `--extra-partition` is read once, with its size in bytes, and a value that is wrong is refused by the field it gets
wrong:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe_seed.partitions import ExtraPartition, Filesystem

var cache = ExtraPartition.parse("tierstore-cache:220GiB:xfs:/var/lib/tierstore-cache:noatime")
assert_equal(cache.size_bytes(), UInt64(236223201280))
assert_equal(cache.filesystem().as_str(), "xfs")
var refused = String()
try:
    _ = ExtraPartition.parse("data:1GiB:xfs:/boot/efi")
except e:
    refused = String(e)
assert_equal(
    refused,
    "--extra-partition's mount point /boot/efi is /boot or below it, which the layout's own partitions use",
)
```

The seed of a machine is two texts, and its `meta-data` is the host id's instance id; the same machine on a seed volume
differs from its network seed in one line, the one that puts the deb into the target:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.rig import Build
from hostkeeper_pxe_seed.seed import DebSource

var network = Build(LinuxPlatform.ARM64)
var volume = Build(LinuxPlatform.ARM64)
volume.deb_source = DebSource.VOLUME
assert_equal(network.seed().meta_data, "instance-id: hostkeeper-node-a\n")
assert_equal(volume.seed().meta_data, network.seed().meta_data)
assert_true(network.seed().user_data.startswith("#cloud-config\n"))
assert_true(network.seed().user_data.find("http://192.0.2.10/deb/hostkeeper_arm64.deb").or_else(-1) >= 0)
assert_true(volume.seed().user_data.find("/dev/disk/by-label/CIDATA").or_else(-1) >= 0)
assert_true(volume.seed().user_data != network.seed().user_data)
```
