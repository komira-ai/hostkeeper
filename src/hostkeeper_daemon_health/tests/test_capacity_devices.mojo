# =============================================================================
# test_capacity_devices.mojo -- the physical disks and the network interfaces of a Linux host's capacity: their filters, their
# serials, their speed and their bounds.
# =============================================================================
#
# The port of four tests of crates/hostkeeper-daemon/tests/capacity.rs: virtual_removable_and_usb_block_devices_are_not_disks,
# disk_serials_are_read_from_the_device_the_disk_or_the_scsi_page, nics_need_a_device_and_carrier_for_their_speed and
# disks_and_nics_are_kept_to_their_bounds. The file's other tests are in test_capacity.mojo, test_capacity_smbios.mojo and
# test_capacity_keeper.mojo.
#
# Changes from the Rust: a list of disks or interfaces is compared as the text `show_*` renders; a block device's `real` directory is
# made with `mkdir_p` and the link to it with `symlink`; the NVMe-sized disk of the serial test whose size does not parse and the disk
# whose size passes `u64` (the sectors times 512 stops at the largest number) are added.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps._sys import join, mkdir_p, symlink

from hostkeeper_daemon_health.capacity import BLOCK_DIR, NET_DIR, read, serial_digest
from hostkeeper_daemon_health.testing_core import padded, put_bytes, put_text
from hostkeeper_daemon_health.testing_core_capacity import show_disks, show_nics
from hostkeeper_daemon_health.testing_scratch import Scratch


def _disks(root: String) raises -> String:
    var found = read(root)
    return show_disks(found.value().baseline.disks)


def _nics(root: String) raises -> String:
    var found = read(root)
    return show_nics(found.value().baseline.nics)


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


# Proves no block device of a loop, ram, zram, device-mapper, md, nbd or optical name is a disk even with a device behind it, nor one
# without a device, nor a removable one, nor one attached through USB, while a SATA disk and an SD card on the board are. Catches USB
# sticks, LVM volumes or RAID arrays churning the disk baseline.
def test_virtual_removable_and_usb_block_devices_are_not_disks() raises:
    var dir = Scratch.new("capacity-disk-filters")
    var root = dir.path
    var board = "sys/devices/pci0000:00/0000:00:17.0"
    var usb = "sys/devices/pci0000:00/0000:00:14.0/usb2/2-1/2-1:1.0/host6/target6:0:0/6:0:0:0"
    mkdir_p(join(root, BLOCK_DIR))
    var names: List[String] = ["loop7", "ram0", "zram0", "dm-0", "md127", "nbd0", "sr0", "sda", "sdb", "sdc", "mmcblk0"]
    for i in range(len(names)):
        var parent = usb if names[i] == "sdc" else board
        var real = join(join(join(root, parent), "block"), names[i])
        mkdir_p(join(real, "device"))
        put_text(join(real, "size"), "2048\n")
        symlink(real, join(join(root, BLOCK_DIR), names[i]))
    # sda says it is fixed, sdb removable; sdc sits behind a USB port; vda has no device.
    put_text(join(root, board + "/block/sda/removable"), "0\n")
    put_text(join(root, board + "/block/sdb/removable"), "1\n")
    put_text(join(root, String(BLOCK_DIR) + "/vda/size"), "2048\n")
    # A link out of the root is not read as a path through a USB port, as it is not under the host's tree at all.
    var outside = Scratch.new("capacity-disk-outside")
    var away = join(join(outside.path, "usb9"), "block/sdz")
    mkdir_p(join(away, "device"))
    put_text(join(away, "size"), "2048\n")
    symlink(away, join(join(root, BLOCK_DIR), "sdz"))
    assert_equal(_disks(root), "mmcblk0=1048576/0,sda=1048576/0,sdz=1048576/0")
    _ = dir^
    _ = outside^


# Proves a disk's serial is read from its device (NVMe, SCSI drivers that give one), from the disk itself (virtio), or from the SCSI
# unit serial page after its header (cut to its length, or the rest when the page says more), trimmed of spaces and zero bytes; a page
# shorter than its header, a blank serial and none at all give 0 (a blank serial file in front of a page falls back to the page); a size
# that does not parse gives 0. Catches the page header hashed with the serial, or a padded serial giving another digest after a
# firmware update.
def test_disk_serials_are_read_from_the_device_the_disk_or_the_scsi_page() raises:
    var dir = Scratch.new("capacity-serials")
    var root = dir.path
    var disks = String(BLOCK_DIR)
    var page = List[UInt8]()
    page.append(0)
    page.append(0x80)
    page.append(0)
    page.append(14)
    page.extend(_bytes("SCSI-PAGE-0001" + chr(0) + chr(0) + "junk"))
    var short_page = List[UInt8]()
    short_page.append(0)
    short_page.append(0x80)
    short_page.append(0)
    short_page.append(0x40)
    short_page.append(UInt8(ord("S")))
    short_page.append(UInt8(ord("C")))
    var stub = List[UInt8]()
    stub.append(0)
    stub.append(0x80)
    stub.append(0)
    var names: List[String] = ["sda", "sdb", "sdc", "sdd", "sde", "sdg", "sdf", "sdh", "vda"]
    for i in range(len(names)):
        mkdir_p(join(join(join(root, disks), names[i]), "device"))
        put_text(join(root, disks + "/" + names[i] + "/size"), "8\n")
    put_text(join(root, disks + "/sda/device/serial"), "  SN0000000000000001\n")
    put_bytes(join(root, disks + "/sdb/device/vpd_pg80"), page)
    put_bytes(join(root, disks + "/sdc/device/vpd_pg80"), short_page)
    put_bytes(join(root, disks + "/sdd/device/vpd_pg80"), stub)
    put_bytes(join(root, disks + "/sde/device/serial"), _bytes(" " + chr(0) + " \n"))
    put_text(join(root, disks + "/sdg/device/serial"), "  \n")
    put_text(join(root, disks + "/sdf/device/model"), "no serial here\n")
    put_text(join(root, disks + "/vda/serial"), "VIRTIO-0001")
    put_bytes(join(root, disks + "/sdh/device/serial"), _bytes("SN" + chr(0) + chr(0) + " \n"))
    put_text(join(root, disks + "/sdf/size"), "not a number\n")
    put_bytes(join(root, disks + "/sdg/device/vpd_pg80"), page)
    var expected = (
        "sda=4096/" + String(serial_digest("SN0000000000000001")) + ",sdb=4096/9258804133276289950"
        + ",sdc=4096/3664354640403570131,sdd=4096/0,sde=4096/0,sdf=0/0,sdg=4096/9258804133276289950"
        + ",sdh=4096/" + String(serial_digest("SN")) + ",vda=4096/7398366513843897074"
    )
    assert_equal(_disks(root), expected)
    assert_equal(serial_digest("SN0000000000000001"), UInt64(6819836585078478694))
    put_text(join(root, disks + "/sda/size"), "18446744073709551615\n")
    assert_true(_disks(root).startswith("sda=18446744073709551615/"))
    _ = dir^


# Proves only interfaces with a device are reported, an SR-IOV virtual function is not, and an interface's speed is its own only while
# it has carrier: no carrier, a carrier that cannot be read and a speed of -1 all give 0. Catches a virtual function or a bond
# churning the NIC baseline, or an unplugged port's last speed read as its link.
def test_nics_need_a_device_and_carrier_for_their_speed() raises:
    var dir = Scratch.new("capacity-nics")
    var root = dir.path
    var nics = String(NET_DIR)
    var names: List[String] = ["enp1s0f0", "enp1s0f1", "enp1s0f2", "enp1s0f3", "enp1s0v0"]
    var carriers: List[String] = ["1", "0", "1", "", "1"]
    var speeds: List[String] = ["25000", "25000", "-1", "10000", "25000"]
    for i in range(len(names)):
        mkdir_p(join(join(join(root, nics), names[i]), "device"))
        if carriers[i].byte_length() > 0:
            put_text(join(root, nics + "/" + names[i] + "/carrier"), carriers[i])
        put_text(join(root, nics + "/" + names[i] + "/speed"), speeds[i])
    mkdir_p(join(root, nics + "/enp1s0v0/device/physfn"))
    mkdir_p(join(root, nics + "/bond0"))
    put_text(join(root, nics + "/enp1s0f3/speed"), "10000")
    assert_equal(_nics(root), "enp1s0f0=25000,enp1s0f1=0,enp1s0f2=0,enp1s0f3=0")
    put_text(join(root, nics + "/enp1s0f0/speed"), "fast")
    assert_equal(_nics(root), "enp1s0f0=0,enp1s0f1=0,enp1s0f2=0,enp1s0f3=0")
    _ = dir^


# Proves the lists keep their bounds: 16 disks and 8 interfaces by name, past them none. Catches a host with many disks or ports
# overrunning the health's bound.
def test_disks_and_nics_are_kept_to_their_bounds() raises:
    var dir = Scratch.new("capacity-bounds")
    var root = dir.path
    var disks = List[String]()
    var nics = List[String]()
    for n in range(20):
        var name = "nvme" + padded(String(n), 2, "0") + "n1"
        mkdir_p(join(join(join(root, BLOCK_DIR), name), "device"))
        var nic = "eth" + padded(String(n), 2, "0")
        mkdir_p(join(join(join(root, NET_DIR), nic), "device"))
        if n < 16:
            disks.append(name + "=0/0")
        if n < 8:
            nics.append(nic + "=0")
    assert_equal(_disks(root), ",".join(disks))
    assert_equal(_nics(root), ",".join(nics))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
