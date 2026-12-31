# =============================================================================
# test_seed_image.mojo -- `seed-image` end to end: through its own command line, over a sealed directory, a settings file and
# the files it names in a scratch directory, reading the fake coordinator over TLS on loopback (the kit of `serve`'s tests).
# Each image is read back by the package's ISO 9660 reader.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/seed_image_tests.rs (the_image_holds_the_volume_seed_of_the_machine_serve_would_install,
# the_volume_label_is_cidata, a_machine_the_inventory_does_not_hold_is_refused, a_deb_whose_digest_differs_from_the_seal_is_refused,
# a_deb_changed_after_the_seal_check_leaves_no_image, the_answer_set_rules_refuse_a_wrong_or_repeated_install,
# reinstall_sets_aside_the_held_rules_as_serves_does, nothing_is_written_over_what_is_at_the_output,
# a_refusal_before_the_image_says_why_and_writes_nothing), and Mojo-only tests of the output's file name
# and of a CA file that is not UTF-8.
#
# Where this differs from the Rust: the files and the run are `seed_image_kit.Setup`; each change to the fake coordinator reads
# the records as a list and sets them whole; a refusal after the image's own checks is `Why`, whose text is the line the Rust
# `Err(String)` holds; "File exists (os error 17)" comes from the operating system's refusal to make `--output` twice;
# a deb cut short reads as `failed to fill whole buffer`, which is what `IoError` says of an unexpected end of file.
#
# Files read, staged from the TLS fixtures of komira's `http_core` under tls/ (the fake coordinator's keys).
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.process_calls import geteuid

from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import HostHeld, PendingEnrollment, RecordState
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe_seed.seed import DebSource
from hostkeeper_steps._sys import chmod, join, lstat, read_file, symlink, unlink

from hostkeeper_pxe._sys import write_bytes
from hostkeeper_pxe.cli_kit import run_step
from hostkeeper_pxe.seed_image import _beside, _file_name, write_image
from hostkeeper_pxe.seed_image_kit import NODE, Setup, file_of, node_seed, repositories_directory
from hostkeeper_pxe.serve_fake import inventory_record, pending_request
from hostkeeper_pxe.serve_kit import ENROLLED, RECORDED, content
from hostkeeper_pxe.serve_sealed import OpenFile, Sealed
from hostkeeper_pxe.serve_sys import current_pid
from hostkeeper_pxe.serve_text import Why
from hostkeeper_pxe.testing import bytes_of, sha256_hex
from hostkeeper_pxe.volume import Volume

comptime ARM64 = ProtoPlatform.PLATFORM_LINUX_ARM64


def _args(*words: String) -> List[String]:
    var out = List[String]()
    for word in words:
        out.append(word.copy())
    return out^


def one_mac(mac: String) -> List[String]:
    var out = List[String]()
    out.append(mac.copy())
    return out^


def _text(bytes: List[UInt8]) -> String:
    return String(unsafe_from_utf8=Span(bytes))


def _refusal(setup: Setup, host: String, mac: String, extra: List[String]) raises -> String:
    """The line `setup` refuses the image of `host` and `mac` with; fails when the image is written."""
    var written = Optional[String]()
    var refused = String()
    try:
        written = Optional[String](setup.run(host, mac, extra))
    except why:
        refused = String(why)
    if written:
        raise Error(String("the image was written: ", written.value()))
    return refused^


def test_the_image_holds_the_volume_seed_of_the_machine_serve_would_install() raises:
    """Proves that the image of a recorded machine that `serve` would install holds, by their Rock Ridge names: the volume
    seed of that machine, made from every input of the settings file's `[serve]` table (install disk, serial console, extra
    partition, kernel parameter, repository directory, daemon config, SSH keys, the boot server's address and HTTP port); a
    `user-data` that is the network seed's for the same machine but for the one line of the deb's source; the network seed's
    `meta-data`; and the sealed deb, byte for byte. The image is mode 0600, the one file in its directory, and the line says
    what was written. Catches a seed input of `serve` that the image leaves out or reads otherwise, a volume seed that still
    fetches the deb from the boot server, a `meta-data` that differs, another platform's deb or a deb not from the sealed
    directory, an image others can read, and a staging file left beside it."""
    var setup = Setup("seed-image-holds", "")
    var repositories = repositories_directory(setup.kit)
    setup.write_settings(String(NODE, 'repositories = "', repositories, '"\n'))
    var line = setup.run("new-1", RECORDED, _args("--platform", "linux-x86_64"))
    var image = read_file(setup.output)
    var user_data = _text(file_of(setup.output, "user-data"))
    var meta_data = _text(file_of(setup.output, "meta-data"))
    var deb = file_of(setup.output, "hostkeeper.deb")
    var network = node_seed(setup.kit, DebSource.BOOT_SERVER)
    assert_equal(user_data, node_seed(setup.kit, DebSource.VOLUME).user_data)
    var network_lines = network.user_data.split("\n")
    var volume_lines = user_data.split("\n")
    assert_equal(len(network_lines), len(volume_lines))
    var differing = List[String]()
    for i in range(len(network_lines)):
        if network_lines[i] != volume_lines[i]:
            differing.append(String(network_lines[i]))
            differing.append(String(volume_lines[i]))
    assert_equal(len(differing), 2)
    assert_equal(
        differing[0],
        (
            '    - "curl --fail --silent --show-error --output /target/var/tmp/hostkeeper.deb'
            ' http://192.0.2.10/deb/hostkeeper_amd64.deb"'
        ),
    )
    assert_equal(
        differing[1],
        (
            '    - "mkdir -p /run/hostkeeper-cidata && mount -o ro /dev/disk/by-label/CIDATA /run/hostkeeper-cidata'
            " && cp /run/hostkeeper-cidata/hostkeeper.deb /target/var/tmp/hostkeeper.deb && umount"
            ' /run/hostkeeper-cidata"'
        ),
    )
    assert_equal(meta_data, network.meta_data)
    assert_true(deb == content(LinuxPlatform.X86_64, "deb", 300))
    assert_equal(
        line,
        String(
            "wrote ",
            setup.output,
            ": the seed volume CIDATA of host new-1 (52:54:00:00:00:01, linux-x86_64), ",
            len(image),
            " bytes, with the deb of hostkeeper 1.2.3 (SHA-256 ",
            sha256_hex(deb),
            ")",
        ),
    )
    assert_equal(lstat(setup.output).value().mode & 0o777, 0o600)
    assert_equal(String(",").join(setup.listed()), "new-1.iso")
    setup.kit.alive()


def test_the_volume_label_is_cidata() raises:
    """Proves that the image written for a machine is a volume labelled `CIDATA`: the volume identifier of its primary volume
    descriptor is `CIDATA` and spaces. With no `--platform`, the record's platform (arm64 here) is installed: the arm64 deb is
    on the volume. Catches an image a NoCloud datasource would not find by its label, and a record's platform not taken when
    `--platform` is not given."""
    var setup = Setup("seed-image-label", "")
    setup.set_platform("new-1", ARM64)
    _ = setup.run("new-1", RECORDED)
    var image = read_file(setup.output)
    var start = 16 * 2048
    assert_equal(_text(List[UInt8](image[start + 1 : start + 6])), "CD001")
    assert_equal(_text(List[UInt8](image[start + 40 : start + 72])), "CIDATA                          ")
    assert_true(file_of(setup.output, "hostkeeper.deb") == content(LinuxPlatform.ARM64, "deb", 300))
    setup.kit.alive()


def test_a_machine_the_inventory_does_not_hold_is_refused() raises:
    """Proves that a machine the inventory does not hold is refused, naming its host id and MAC: a host id no record has, and
    a MAC the record of the host id does not hold (one another record holds, and one no record holds). No image, and no part
    of one, is written. Catches an image written for a machine nobody recorded, or for one record's host id with another
    record's MAC."""
    var setup = Setup("seed-image-unknown", "")
    var hosts = _args("nobody-1", "new-1", "new-1")
    var macs = _args(RECORDED, ENROLLED, "52:54:00:00:00:99")
    var whys = _args(
        "host nobody-1, MAC 52:54:00:00:00:01: no inventory record has that host id",
        "host new-1, MAC 52:54:00:00:00:02: the record of host new-1 does not hold that MAC",
        "host new-1, MAC 52:54:00:00:00:99: the record of host new-1 does not hold that MAC",
    )
    for i in range(3):
        assert_equal(
            _refusal(setup, hosts[i], macs[i], _args("--platform", "linux-x86_64")), whys[i], String(hosts[i], " ", macs[i])
        )
        assert_equal(len(setup.listed()), 0, String(hosts[i], " ", macs[i]))
    setup.kit.alive()


def test_a_deb_whose_digest_differs_from_the_seal_is_refused() raises:
    """Proves that a deb whose bytes differ from the seal's (its size kept, so only the digest tells) is refused as `serve`
    refuses it at its start, naming the file and both digests; no image is written. Catches a deb copied onto the volume
    without the seal check, or one checked by its size alone."""
    var setup = Setup("seed-image-digest", "")
    var deb = join(setup.kit.dir, "deb/hostkeeper_amd64.deb")
    var sealed = sha256_hex(read_file(deb))
    var other = List[UInt8](length=300, fill=UInt8(ord("x")))
    write_bytes(deb, other)
    assert_equal(
        _refusal(setup, "new-1", RECORDED, _args("--platform", "linux-x86_64")),
        String(
            setup.kit.dir,
            ": deb/hostkeeper_amd64.deb: its SHA-256 is ",
            sha256_hex(other),
            ", and the seal says ",
            sealed,
        ),
    )
    assert_equal(len(setup.listed()), 0)
    setup.kit.alive()


def _volume_of(deb: ArcPointer[OpenFile]) -> Volume:
    return Volume("u\n", "m\n", deb)


def test_a_deb_changed_after_the_seal_check_leaves_no_image() raises:
    """Proves that a deb changed in place after the seal check, while it is copied, is refused once copied: its digest as
    copied is not the seal's. A deb cut short after the check is refused by the read. Either way the staging file is removed
    and no image is written. Catches a deb copied from the file's current bytes without a second look at the digest, and a
    failed run that leaves its staging file behind."""
    var setup = Setup("seed-image-changed", "")
    var sealed = Sealed.open(setup.kit.dir)
    var deb = sealed.file("deb/hostkeeper_amd64.deb").value()
    var other = List[UInt8](length=300, fill=UInt8(ord("y")))
    write_bytes(join(setup.kit.dir, "deb/hostkeeper_amd64.deb"), other)
    var volume = _volume_of(deb)
    var changed = String()
    try:
        _ = write_image(setup.output, volume)
    except why:
        changed = String(why)
    assert_equal(
        changed,
        String(
            "deb/hostkeeper_amd64.deb: its SHA-256 as copied onto the volume is ",
            sha256_hex(other),
            ", and the seal says ",
            deb[].sha256(),
            ": the deb changed after the seal was checked",
        ),
    )
    assert_equal(len(setup.listed()), 0)
    write_bytes(join(setup.kit.dir, "deb/hostkeeper_amd64.deb"), bytes_of("cut"))
    var cut = String()
    try:
        _ = write_image(setup.output, volume)
    except why:
        cut = String(why)
    assert_equal(cut, String(setup.output, ": failed to fill whole buffer"))
    assert_equal(len(setup.listed()), 0)
    setup.kit.alive()


def _change(which: Int, setup: Setup) raises:
    """The change number `which` makes to the fake coordinator's records of `new-1` (the first) and `old-1`."""
    var fake = setup.kit.fake()
    var records = fake.records()
    if which == 0:
        records[0] = inventory_record("new-1", one_mac(RECORDED), True)
    elif which == 1:
        records[0].host_held = HostHeld(HostHeld.HOST_HELD_RETIRED)
    elif which == 2:
        records[0].state = RecordState(RecordState.RECORD_STATE_CLOSED)
    elif which == 3:
        var pending = List[PendingEnrollment]()
        pending.append(pending_request("req-1", "new-1"))
        fake.set_pending(pending^)
    elif which == 4:
        records.append(inventory_record("dup-1", one_mac(RECORDED), False))
    elif which == 5:
        records[0].platform = ProtoPlatform(ProtoPlatform.PLATFORM_DARWIN_ARM64)
    else:
        records[0].platform = ProtoPlatform(ARM64)
    fake.set_records(records^)


def test_the_answer_set_rules_refuse_a_wrong_or_repeated_install() raises:
    """Proves that the answer set's rules against a wrong or repeated install each refuse the image with the reason `serve`
    logs, naming the host id and MAC: a host enrolled against the record, a host id held as retired, an approval window
    closed, a pending request matching the record, a MAC two records hold, a record whose platform is not one this server
    installs, and a record whose platform has no boot set. Then the volume's own: a `--platform` that disagrees with the
    record's, a record with no platform and no `--platform`, and a `--platform` with no boot set. No image is written in any of
    those; a `--platform` that agrees with the record's writes one. Catches a volume that installs a machine `serve` would
    not, a second install of a live host, and an install of another platform than the record's."""
    var machine = "host new-1, MAC 52:54:00:00:00:01"
    var x86 = _args("--platform", "linux-x86_64")
    var x86_reinstalled = _args("--platform", "linux-x86_64", "--reinstall", "new-1")
    var arguments = List[List[String]]()
    arguments.append(x86.copy())
    arguments.append(x86.copy())
    arguments.append(x86.copy())
    arguments.append(x86.copy())
    arguments.append(x86_reinstalled.copy())
    arguments.append(x86_reinstalled.copy())
    arguments.append(List[String]())
    var whys = List[String]()
    whys.append(String(machine, ": not installed: the record of host new-1: a host is enrolled against it"))
    whys.append(String(machine, ": not installed: the record of host new-1: that id is retired"))
    whys.append(String(machine, ": not installed: the record of host new-1: its approval window is closed"))
    whys.append(String(machine, ": not installed: the record of host new-1: the pending request req-1 matches it"))
    whys.append(String(machine, ": not installed: the records of hosts new-1, dup-1 hold the same MAC"))
    whys.append(
        String(
            machine,
            ": not installed: the record of host new-1 states the platform PLATFORM_DARWIN_ARM64, which is not installed",
        )
    )
    whys.append(
        String(machine, ": not installed: the record of host new-1 is linux-arm64, which has no boot set here")
    )
    for n in range(7):
        var one = List[LinuxPlatform]()
        one.append(LinuxPlatform.X86_64)
        var setup = Setup(String("seed-image-rule-", n), "", one^)
        _change(n, setup)
        assert_equal(_refusal(setup, "new-1", RECORDED, arguments[n]), whys[n], String("rule ", n))
        assert_equal(len(setup.listed()), 0, String("rule ", n))
    var disagrees = Setup("seed-image-disagrees", "")
    disagrees.set_platform("new-1", ARM64)
    assert_equal(
        _refusal(disagrees, "new-1", RECORDED, x86),
        String(machine, ": the record's platform is linux-arm64, and --platform says linux-x86_64"),
    )
    var only = List[LinuxPlatform]()
    only.append(LinuxPlatform.X86_64)
    var x86_only = Setup("seed-image-x86-only", "", only^)
    assert_equal(
        _refusal(x86_only, "new-1", RECORDED, List[String]()),
        String(machine, ": the record states no platform: give --platform linux-x86_64 or linux-arm64"),
    )
    assert_equal(
        _refusal(x86_only, "new-1", RECORDED, _args("--platform", "linux-arm64")),
        String(machine, ": linux-arm64 has no boot set in ", x86_only.kit.dir),
    )
    assert_equal(len(disagrees.listed()), 0)
    assert_equal(len(x86_only.listed()), 0)
    _ = disagrees.run("new-1", RECORDED, _args("--platform", "linux-arm64"))
    assert_equal(String(",").join(disagrees.listed()), "new-1.iso")
    disagrees.kit.alive()
    x86_only.kit.alive()


def test_reinstall_sets_aside_the_held_rules_as_serves_does() raises:
    """Proves that `--reinstall`, on the command line or in the settings file's `reinstall`, sets aside for its host id the
    rules that a host or a pending request keeps a record out, as `serve`'s does: a record a pending request matches gets its
    image, and the enrolled host `old-1` gets its image either way. One that names no record refuses the image, as it
    refuses `serve`'s start. The settings file's mode, router here, does not keep out a record with no platform given one by
    `--platform`: the volume is not the router's boot file. Catches a `--reinstall` that is ignored, one read from only one of
    the two places, one that names nothing and is taken, and a router-mode rule applied to a volume."""
    var setup = Setup("seed-image-reinstall", "")
    var fake = setup.kit.fake()
    var records = fake.records()
    records[1].platform = ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_X86_64)
    fake.set_records(records^)
    var pending = List[PendingEnrollment]()
    pending.append(pending_request("req-1", "new-1"))
    fake.set_pending(pending^)
    _ = setup.run("new-1", RECORDED, _args("--platform", "linux-x86_64", "--reinstall", "new-1"))
    unlink(setup.output)
    fake.set_pending(List[PendingEnrollment]())
    _ = setup.run("old-1", ENROLLED, _args("--reinstall", "old-1"))
    assert_equal(String(",").join(setup.listed()), "new-1.iso")
    unlink(setup.output)
    setup.write_settings('reinstall = ["old-1"]\n')
    _ = setup.run("old-1", ENROLLED)
    unlink(setup.output)
    assert_equal(
        _refusal(setup, "new-1", RECORDED, _args("--platform", "linux-x86_64", "--reinstall", "nobody-1")),
        "--reinstall nobody-1: no inventory record has that host id",
    )
    setup.write_settings("")
    var content = _text(read_file(setup.settings))
    write_bytes(setup.settings, bytes_of(content.replace('"proxy"', '"router"')))
    _ = setup.run("new-1", RECORDED, _args("--platform", "linux-x86_64"))
    assert_equal(String(",").join(setup.listed()), "new-1.iso")
    setup.kit.alive()


def test_nothing_is_written_over_what_is_at_the_output() raises:
    """Proves that nothing is written over what is at `--output`: a file (left as it was), or a link that leads nowhere. A
    file put there after the check is not replaced either: the move refuses, the file is as it was, and the staging file is
    removed. Catches an image written over a file, through a link, or over a file made while the image was being written."""
    var setup = Setup("seed-image-exists", "")
    write_bytes(setup.output, bytes_of("keep"))
    var refused = String(setup.output, ": something is there already: name a new file")
    assert_equal(_refusal(setup, "new-1", RECORDED, _args("--platform", "linux-x86_64")), refused)
    assert_equal(_text(read_file(setup.output)), "keep")
    unlink(setup.output)
    symlink("/nonexistent-target", setup.output)
    assert_equal(_refusal(setup, "new-1", RECORDED, _args("--platform", "linux-x86_64")), refused)
    unlink(setup.output)
    var sealed = Sealed.open(setup.kit.dir)
    var deb = sealed.file("deb/hostkeeper_amd64.deb").value()
    write_bytes(setup.output, bytes_of("keep"))
    var volume = _volume_of(deb)
    var made = String()
    try:
        _ = write_image(setup.output, volume)
    except why:
        made = String(why)
    assert_equal(made, String(setup.output, ": File exists (os error 17)"))
    assert_equal(_text(read_file(setup.output)), "keep")
    assert_equal(String(",").join(setup.listed()), "new-1.iso")
    setup.kit.alive()


def _swap_output(args: List[String], output: String) -> List[String]:
    var out = args.copy()
    for i in range(len(out)):
        if out[i] == "--output":
            out[i + 1] = output.copy()
    return out^


def test_a_refusal_before_the_image_says_why_and_writes_nothing() raises:
    """Proves that each refusal before the image says why on one line and writes nothing: a settings file that is not there,
    a `[serve]` table without a flag `serve` needs, a coordinator that refuses the token, a coordinator that is not an https
    URL, a CA file that is not there, a token file others can read, a boot server address that names no host, an HTTP port of
    0, a directory with no seal, an output that names no file, and an output in a directory that is not there. Catches a
    refusal that writes a part of an image, or one that does not say what to fix."""
    var setup = Setup("seed-image-refusals", "")
    var line = _args("--platform", "linux-x86_64")
    var text = _text(read_file(setup.settings))
    unlink(setup.settings)
    var why = _refusal(setup, "new-1", RECORDED, line)
    assert_true(why.startswith(String(setup.settings, ": ")), why)
    write_bytes(setup.settings, bytes_of(text.replace('mode = "proxy"\n', "")))
    why = _refusal(setup, "new-1", RECORDED, line)
    assert_true("--mode <MODE>" in why, why)
    setup.write_settings("")
    setup.kit.fake().set_refuse(16, "unauthorized")
    assert_equal(
        _refusal(setup, "new-1", RECORDED, line),
        "the coordinator could not be read: Enrollment.ListRecords: Unauthenticated: unauthorized",
    )
    setup.kit.fake().set_refuse(-1, "")
    var again = _text(read_file(setup.settings))
    var endpoint = setup.kit.coordinator.endpoint()
    var plain = endpoint.replace("https://", "http://")
    write_bytes(setup.settings, bytes_of(again.replace(endpoint, plain)))
    assert_equal(
        _refusal(setup, "new-1", RECORDED, line), String('--coordinator "', plain, '" is not https://<host>[:<port>]')
    )
    setup.write_settings("")
    var ca = read_file(setup.kit.ca)
    unlink(setup.kit.ca)
    why = _refusal(setup, "new-1", RECORDED, line)
    assert_true(why.startswith(String(setup.kit.ca, ": ")), why)
    write_bytes(setup.kit.ca, ca)
    chmod(setup.kit.token, 0o644)
    why = _refusal(setup, "new-1", RECORDED, line)
    assert_true(why.startswith("--token-file: "), why)
    chmod(setup.kit.token, 0o600)
    setup.write_settings('http-listen = "0.0.0.0:0"\n')
    assert_equal(
        _refusal(setup, "new-1", RECORDED, line), "--address 192.0.2.10: the boot server's HTTP port is 0"
    )
    var listen = _text(read_file(setup.settings))
    write_bytes(
        setup.settings, bytes_of(listen.replace("192.0.2.10", "0.0.0.0").replace('http-listen = "0.0.0.0:0"\n', ""))
    )
    assert_equal(
        _refusal(setup, "new-1", RECORDED, line),
        "--address 0.0.0.0: the boot server's address 0.0.0.0 names no one host",
    )
    setup.write_settings("")
    unlink(join(setup.kit.dir, "seal.json"))
    why = _refusal(setup, "new-1", RECORDED, line)
    assert_true(why.startswith(String(setup.kit.dir, ": seal.json cannot be read")), why)
    assert_equal(len(setup.listed()), 0)
    var sealed_again = Setup("seed-image-outputs", "")
    var args = sealed_again.args("new-1", RECORDED, line)
    var missing = join(sealed_again.kit.root, "missing")
    var dotdot = join(missing, "..")
    why = String()
    try:
        _ = sealed_again.run_args(_swap_output(args, dotdot))
    except refused:
        why = String(refused)
    assert_equal(why, String(dotdot, ": names no file"))
    var inside = join(missing, "new-1.iso")
    try:
        _ = sealed_again.run_args(_swap_output(args, inside))
    except refused:
        why = String(refused)
    assert_equal(
        why,
        String(
            join(missing, String(".new-1.iso.", current_pid(), ".partial")), ": No such file or directory (os error 2)"
        ),
    )
    assert_equal(len(sealed_again.listed()), 0)
    sealed_again.kit.alive()
    setup.kit.alive()


def test_a_ca_file_that_is_not_utf8_is_refused_naming_it() raises:
    """Proves that a CA file (the settings' `ca-file`) whose bytes are not UTF-8 refuses the image with one line naming the
    file, that the coordinator is sent no call, and that nothing is written. Catches a CA read as text without a check of its
    bytes."""
    var setup = Setup("seed-image-ca-utf8", "")
    var not_text: List[UInt8] = [UInt8(0x2D), UInt8(0x2D), UInt8(0xFF), UInt8(0xFE), UInt8(0x0A)]
    write_bytes(setup.kit.ca, not_text)
    assert_equal(
        _refusal(setup, "new-1", RECORDED, _args("--platform", "linux-x86_64")), String(setup.kit.ca, ": not UTF-8")
    )
    assert_equal(setup.kit.fake().calls(), 0)
    assert_equal(len(setup.listed()), 0)


def test_seed_image_exits_0_once_written_1_when_refused_and_2_when_it_does_not_parse() raises:
    """Proves that `seed-image` exits 0 with one line on standard output once its image is written, 1 with the one line
    `pxe seed-image: <why>` on standard error when it is refused (here, as the image is there already), and 2 for a command
    line that does not parse (a MAC that is not one); neither `serve` nor a step is reached. Catches a refused image that exits
    0, a success that prints nothing, and a bad MAC taken as the empty one."""
    var setup = Setup("cli-seed-image", "")
    var owner = geteuid()
    var written = setup.args("new-1", RECORDED, _args("--platform", "linux-x86_64"))
    var first = run_step(written, owner, List[Int]())
    assert_equal(first.status, 0, String(first))
    assert_equal(first.err, "")
    assert_equal(first.out.count("\n"), 1, first.out)
    assert_true(
        first.out.startswith(String("wrote ", setup.output, ": the seed volume CIDATA of host new-1 ")), first.out
    )
    var second = run_step(written, owner, List[Int]())
    assert_equal(second.status, 1)
    assert_equal(second.out, "")
    assert_equal(
        second.err, String("pxe seed-image: ", setup.output, ": something is there already: name a new file\n")
    )
    var bad = setup.args("new-1", "not-a-mac", _args("--platform", "linux-x86_64"))
    var third = run_step(bad, owner, List[Int]())
    assert_equal(third.status, 2)
    assert_equal(third.out, "")
    assert_true("invalid value 'not-a-mac' for '--mac <MAC>'" in third.err, third.err)
    setup.kit.alive()


def test_the_output_names_its_file_and_its_directory_by_the_last_component() raises:
    """Proves that the file name of `--output` is its last component (none for a path that ends in `..`, `.` or the root, or
    is empty), and that the staging file is made in the directory of `--output`, a bare name's being the working directory.
    Catches a staging file made in another directory than the image's, from which the move would cross a file system."""
    assert_equal(_file_name("/a/b.iso").value(), "b.iso")
    assert_equal(_file_name("b.iso").value(), "b.iso")
    assert_equal(_file_name("/a/b.iso/").value(), "b.iso")
    assert_equal(_file_name("/a/./b.iso").value(), "b.iso")
    assert_false(Bool(_file_name("/a/..")))
    assert_false(Bool(_file_name("/")))
    assert_false(Bool(_file_name("")))
    assert_equal(_beside("/a/b.iso", ".p"), "/a/.p")
    assert_equal(_beside("/a/b.iso/", ".p"), "/a/.p")
    assert_equal(_beside("b.iso", ".p"), ".p")
    assert_equal(_beside("/b.iso", ".p"), "/.p")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
