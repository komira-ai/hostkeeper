# =============================================================================
# test_menu.mojo -- the boot menus: the fixed `grub.cfg`, the install menu of
# each platform and the local-disk menu, each against its golden by exact
# equality; and the choice between them for every case of network-install.md
# section 11 ("Boot menu").
# =============================================================================
#
# The port of crates/hostkeeper-pxe-seed/tests/menu.rs (grub_cfg_is_the_golden,
# the_install_menu_of_each_platform_is_its_golden, a_port_other_than_80_is_in_every_url_of_the_menu,
# the_local_disk_menu_is_the_golden, a_mac_in_the_answer_set_whose_platform_agrees_gets_the_install_menu,
# proxy_mode_installs_a_record_with_no_platform_as_the_platform_grub_states,
# router_mode_boots_the_disk_of_a_record_with_no_platform, a_platform_that_disagrees_with_grub_boots_the_disk,
# a_mac_not_in_the_answer_set_boots_the_disk,
# a_malformed_mac_or_an_unknown_cpu_boots_the_disk_without_asking_the_answer_set,
# every_spelling_of_a_mac_is_the_one_mac, only_a_path_ending_in_the_menu_directory_cpu_and_mac_is_a_menu_request,
# each_reason_reads_whole, grub_cfg_reads_as_one_configfile_of_the_menu_of_grubs_cpu_and_mac,
# each_install_menu_reads_as_one_entry_booting_its_platform_with_its_seed, the_local_disk_menu_reads_as_one_entry_that_exits,
# the_grub_reader_splits_an_unescaped_semicolon_and_refuses_what_it_does_not_model).
#
# Files read, staged from //crates/hostkeeper-pxe-seed:tests/golden under golden/: grub.cfg, local-disk.cfg,
# install-x86_64.cfg, install-arm64.cfg, install-x86_64-port-8080.cfg.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_enrollment.names import MacAddress
from hostkeeper_pxe_seed.grub_read import Command, Part, Script, read
from hostkeeper_pxe_seed.inputs import LinuxPlatform, Record
from hostkeeper_pxe_seed.layout import MENU_DIR
from hostkeeper_pxe_seed.menu import (
    AnswerSet,
    GRUB_CFG,
    LOCAL_DISK_MENU,
    LocalDiskReason,
    MenuChoice,
    MenuRequest,
    Mode,
    install_menu,
)
from hostkeeper_pxe_seed.rig import NODE_MAC, iso, record, server, server_on
from hostkeeper_wire import HostId


def _golden(name: String) raises -> String:
    """The checked-in golden `name`."""
    with open(String("golden/", name), "r") as f:
        return f.read()


def _quote_text(text: String) -> String:
    """`text` in quotes, for a failure message."""
    return String('"', text, '"')


def _mac() raises -> MacAddress:
    """The MAC of the machine the tests install."""
    return MacAddress.parse(NODE_MAC)


struct _OnlyThis(AnswerSet):
    """An answer set that holds a record for one MAC alone."""

    var mac: MacAddress
    var record: Optional[Record]

    def __init__(out self, mac: MacAddress, record: Optional[Record]):
        self.mac = mac.copy()
        self.record = record.copy()

    def lookup(mut self, mac: MacAddress) -> Optional[Record]:
        if mac == self.mac:
            return self.record.copy()
        return Optional[Record]()


struct _Asked(AnswerSet):
    """An answer set that holds a record for every MAC, and says whether it was asked."""

    var record: Record
    var asked: Bool

    def __init__(out self, record: Record):
        self.record = record.copy()
        self.asked = False

    def lookup(mut self, mac: MacAddress) -> Optional[Record]:
        self.asked = True
        return Optional[Record](self.record.copy())


def _choose(path: String, mode: Mode, held: Optional[Record]) raises -> MenuChoice:
    """The choice for `path` when the answer set holds `held` for the MAC of the tests and nothing else."""
    var request = MenuRequest.parse(path)
    if not request:
        raise Error(String("not a menu path: ", path))
    var answers = _OnlyThis(_mac(), held)
    return request.value().choose(mode, answers)


def _modes() -> List[Mode]:
    """Both modes."""
    var out = List[Mode]()
    out.append(Mode.PROXY)
    out.append(Mode.ROUTER)
    return out^


def _assert_install(choice: MenuChoice, mac: MacAddress, node: Record, platform: LinuxPlatform) raises:
    """Asserts `choice` is an install of `platform` on the machine of `mac`, carrying `node`."""
    assert_true(choice.is_install(), String(choice))
    var install = choice.install.value().copy()
    assert_true(install.mac() == mac)
    assert_true(install.record() == node)
    assert_true(install.platform() == platform)


def _menu_path(platform: LinuxPlatform) -> String:
    """The menu path GRUB of `platform` asks for."""
    return String("grub/hostkeeper/", platform.grub_cpu(), "/", NODE_MAC)


def test_grub_cfg_is_the_golden() raises:
    """Proves `GRUB_CFG` is the golden and its one command loads the menu of GRUB's CPU and MAC from the menu directory. Catches a `grub.cfg` that differs between machines or loads anything but the menu of GRUB's CPU and MAC from the menu directory."""
    assert_equal(String(GRUB_CFG), _golden("grub.cfg"))
    assert_true(String(GRUB_CFG).find(String("/", MENU_DIR, "/${grub_cpu}/${net_default_mac}")).or_else(-1) >= 0)


def test_the_install_menu_of_each_platform_is_its_golden() raises:
    """Proves the install menu of each platform is its golden and the `;` of `ds=nocloud;s=` is escaped. Catches an install menu that loads another platform's kernel, waits at a menu, or leaves the `;` unescaped, where it would end GRUB's command."""
    var names = List[String]()
    names.append("install-x86_64.cfg")
    names.append("install-arm64.cfg")
    var platforms = LinuxPlatform.ALL()
    for i in range(2):
        assert_equal(
            install_menu(server(), platforms[i], iso(platforms[i]), _mac()),
            _golden(names[i]),
            String(platforms[i]),
        )
    var x86 = install_menu(server(), LinuxPlatform.X86_64, iso(LinuxPlatform.X86_64), _mac())
    assert_true(x86.find("ds=nocloud\\;s=").or_else(-1) >= 0)


def test_a_port_other_than_80_is_in_every_url_of_the_menu() raises:
    """Proves a boot server on port 8080 has its port in every URL of the menu and port 80 is written nowhere. Catches a port that is dropped from the URLs, and a port 80 that is written out, which a GRUB that reads no port in `(http,...)` would not take."""
    var menu = install_menu(server_on(8080), LinuxPlatform.X86_64, iso(LinuxPlatform.X86_64), _mac())
    assert_equal(menu, _golden("install-x86_64-port-8080.cfg"))
    var plain = install_menu(server(), LinuxPlatform.X86_64, iso(LinuxPlatform.X86_64), _mac())
    assert_equal(plain.find(":80").or_else(-1), -1)


def test_the_local_disk_menu_is_the_golden() raises:
    """Proves the local-disk menu is the golden. Catches a local-disk menu that waits, or does anything but hand the boot back to the firmware."""
    assert_equal(String(LOCAL_DISK_MENU), _golden("local-disk.cfg"))


def test_a_mac_in_the_answer_set_whose_platform_agrees_gets_the_install_menu() raises:
    """Proves a MAC of the answer set whose recorded platform is the one GRUB states gets the install menu of that platform, in either mode on either platform. Catches an install of a record whose platform GRUB agrees with being refused, and a menu naming another MAC's seed."""
    var platforms = LinuxPlatform.ALL()
    var modes = _modes()
    for p in range(len(platforms)):
        var platform = platforms[p]
        var node = record("node-a", Optional[String](), Optional[LinuxPlatform](platform))
        for m in range(len(modes)):
            var choice = _choose(_menu_path(platform), modes[m], Optional[Record](node.copy()))
            _assert_install(choice, _mac(), node, platform)
            assert_equal(
                choice.install.value().menu(server(), iso(platform)),
                install_menu(server(), platform, iso(platform), _mac()),
            )


def test_proxy_mode_installs_a_record_with_no_platform_as_the_platform_grub_states() raises:
    """Proves in proxy mode a record with no platform is installed as the platform GRUB states. Catches a proxy-mode record with no platform that is not installed, or installed with a platform other than the one GRUB states."""
    var node = record("node-a", Optional[String](), Optional[LinuxPlatform]())
    var platforms = LinuxPlatform.ALL()
    for p in range(len(platforms)):
        var choice = _choose(_menu_path(platforms[p]), Mode.PROXY, Optional[Record](node.copy()))
        _assert_install(choice, _mac(), node, platforms[p])


def test_router_mode_boots_the_disk_of_a_record_with_no_platform() raises:
    """Proves in router mode a record with no platform boots the local disk, for the reason that it has no platform. Catches a router-mode install of a record that states no platform."""
    var node = record("node-a", Optional[String](), Optional[LinuxPlatform]())
    var platforms = LinuxPlatform.ALL()
    for p in range(len(platforms)):
        var choice = _choose(_menu_path(platforms[p]), Mode.ROUTER, Optional[Record](node.copy()))
        assert_true(
            choice == MenuChoice.local_disk(LocalDiskReason.no_platform(_mac(), node.host_id)), String(choice)
        )


def test_a_platform_that_disagrees_with_grub_boots_the_disk() raises:
    """Proves a record whose platform is not the one GRUB states boots the local disk, in each direction and each mode. Catches the wrong kernel booted on a machine whose record was typed with the wrong platform."""
    var recorded_platforms = List[LinuxPlatform]()
    var stated_platforms = List[LinuxPlatform]()
    recorded_platforms.append(LinuxPlatform.X86_64)
    stated_platforms.append(LinuxPlatform.ARM64)
    recorded_platforms.append(LinuxPlatform.ARM64)
    stated_platforms.append(LinuxPlatform.X86_64)
    var modes = _modes()
    for i in range(2):
        var node = record("node-a", Optional[String](), Optional[LinuxPlatform](recorded_platforms[i]))
        for m in range(len(modes)):
            var choice = _choose(_menu_path(stated_platforms[i]), modes[m], Optional[Record](node.copy()))
            var want = MenuChoice.local_disk(
                LocalDiskReason.platform_disagrees(_mac(), node.host_id, recorded_platforms[i], stated_platforms[i])
            )
            assert_true(choice == want, String(choice))


def test_a_mac_not_in_the_answer_set_boots_the_disk() raises:
    """Proves a MAC that is not in the answer set boots the local disk, in either mode on either platform. Catches an install of a MAC that is not in the answer set: enrolled, retired, pending, or never recorded."""
    var platforms = LinuxPlatform.ALL()
    var modes = _modes()
    for p in range(len(platforms)):
        for m in range(len(modes)):
            var choice = _choose(_menu_path(platforms[p]), modes[m], Optional[Record]())
            assert_true(choice == MenuChoice.local_disk(LocalDiskReason.not_in_answer_set(_mac())), String(choice))


def test_a_malformed_mac_or_an_unknown_cpu_boots_the_disk_without_asking_the_answer_set() raises:
    """Proves a malformed MAC or a CPU of a platform this design does not install boots the local disk without the answer set being asked, in either mode. Catches a malformed MAC or a CPU that reaches the answer set or an install."""
    var node = record("node-a", Optional[String](), Optional[LinuxPlatform](LinuxPlatform.X86_64))
    var paths = List[String]()
    var reasons = List[LocalDiskReason]()
    paths.append("grub/hostkeeper/x86_64/")
    reasons.append(LocalDiskReason.malformed_mac())
    paths.append("grub/hostkeeper/x86_64/52:54:00:12:34")
    reasons.append(LocalDiskReason.malformed_mac())
    paths.append("grub/hostkeeper/x86_64/52:54:00:12:34:5g")
    reasons.append(LocalDiskReason.malformed_mac())
    paths.append("grub/hostkeeper/x86_64/52:54-00:12:34:56")
    reasons.append(LocalDiskReason.malformed_mac())
    paths.append("grub/hostkeeper/x86_64/${net_default_mac}")
    reasons.append(LocalDiskReason.malformed_mac())
    paths.append("grub/hostkeeper/i386/52:54:00:12:34:56")
    reasons.append(LocalDiskReason.unknown_cpu(_mac()))
    paths.append("grub/hostkeeper/arm/52:54:00:12:34:56")
    reasons.append(LocalDiskReason.unknown_cpu(_mac()))
    paths.append("grub/hostkeeper/X86_64/52:54:00:12:34:56")
    reasons.append(LocalDiskReason.unknown_cpu(_mac()))
    paths.append("grub/hostkeeper//52:54:00:12:34:56")
    reasons.append(LocalDiskReason.unknown_cpu(_mac()))
    var modes = _modes()
    for i in range(len(paths)):
        for m in range(len(modes)):
            var answers = _Asked(node)
            var request = MenuRequest.parse(paths[i])
            var choice = request.value().choose(modes[m], answers)
            assert_true(choice == MenuChoice.local_disk(reasons[i]), paths[i])
            assert_false(answers.asked, String(paths[i], ": the answer set was asked"))


def test_every_spelling_of_a_mac_is_the_one_mac() raises:
    """Proves every spelling of a MAC is found as the one MAC in the answer set and its seed URL has the one spelling. Catches a MAC that GRUB or a firmware spells in upper case or with `-` that is not found in the answer set, or whose seed URL is not the one spelling."""
    var node = record("node-a", Optional[String](), Optional[LinuxPlatform](LinuxPlatform.X86_64))
    var spellings = List[String]()
    spellings.append("52:54:00:12:34:56")
    spellings.append("52:54:00:12:34:5A")
    spellings.append("52-54-00-12-34-56")
    spellings.append("525400123456")
    for i in range(len(spellings)):
        var expected = MacAddress.parse(spellings[i])
        var answers = _OnlyThis(expected, Optional[Record](node.copy()))
        var path = String("grub/hostkeeper/x86_64/", spellings[i])
        var request = MenuRequest.parse(path)
        var choice = request.value().choose(Mode.ROUTER, answers)
        _assert_install(choice, expected, node, LinuxPlatform.X86_64)
        var menu = choice.install.value().menu(server(), iso(LinuxPlatform.X86_64))
        assert_true(menu.find(String("/seed/", expected, "/")).or_else(-1) >= 0, spellings[i])


def test_only_a_path_ending_in_the_menu_directory_cpu_and_mac_is_a_menu_request() raises:
    """Proves only a path whose last three components are the menu directory, a CPU and a MAC is a menu request, whatever prefix GRUB uses. Catches a TFTP path that is not a menu path read as one, so that `hostkeeper-pxe` would serve a menu for a file it should refuse; and the prefixes GRUB may use not read as the menu."""
    var none = List[String]()
    none.append(String())
    none.append("grub/grub.cfg")
    none.append("hostkeeper/x86_64")
    none.append("x86_64/52:54:00:12:34:56")
    none.append("grub/menus/x86_64/52:54:00:12:34:56")
    none.append("grub/hostkeeper/x86_64/52:54:00:12:34:56/extra")
    none.append("grub/Hostkeeper/x86_64/52:54:00:12:34:56")
    for i in range(len(none)):
        assert_false(Bool(MenuRequest.parse(none[i])), _quote_text(none[i]))
    var node = record("node-a", Optional[String](), Optional[LinuxPlatform](LinuxPlatform.X86_64))
    var menus = List[String]()
    menus.append("hostkeeper/x86_64/52:54:00:12:34:56")
    menus.append("/grub/hostkeeper/x86_64/52:54:00:12:34:56")
    menus.append("grub/hostkeeper/x86_64/52:54:00:12:34:56")
    menus.append("boot/grub/hostkeeper/x86_64/52:54:00:12:34:56")
    for i in range(len(menus)):
        assert_true(_choose(menus[i], Mode.ROUTER, Optional[Record](node.copy())).is_install(), menus[i])
    var tail_request = MenuRequest.parse("a/hostkeeper/x86_64/mac")
    assert_true(tail_request.value() == MenuRequest("x86_64", "mac"))


def test_each_reason_reads_whole() raises:
    """Proves each reason of a local-disk menu reads whole, with the MAC, the host id and both platforms. Catches a log line that loses the MAC, the host id or either platform of a refusal."""
    var host_id = HostId.parse("node-a")
    assert_equal(String(LocalDiskReason.malformed_mac()), "the menu path's MAC is not well-formed")
    assert_equal(
        String(LocalDiskReason.unknown_cpu(_mac())),
        String(NODE_MAC, ": the menu path's CPU is not x86_64 or arm64, a platform this server installs"),
    )
    assert_equal(String(LocalDiskReason.not_in_answer_set(_mac())), String(NODE_MAC, ": not in the answer set"))
    assert_equal(
        String(
            LocalDiskReason.platform_disagrees(_mac(), host_id, LinuxPlatform.ARM64, LinuxPlatform.X86_64)
        ),
        String(NODE_MAC, ": the record of host node-a is linux-arm64, and GRUB states linux-x86_64"),
    )
    assert_equal(
        String(LocalDiskReason.no_platform(_mac(), host_id)),
        String(NODE_MAC, ": the record of host node-a has no platform, which router mode needs"),
    )


def _spelled(script: Script, commands: List[Command]) -> List[List[String]]:
    """The words of each command, each spelled with its variables as `${name}`."""
    var out = List[List[String]]()
    for i in range(len(commands)):
        out.append(commands[i].spelled())
    return out^


def test_grub_cfg_reads_as_one_configfile_of_the_menu_of_grubs_cpu_and_mac() raises:
    """Proves GRUB reads `GRUB_CFG` as one `configfile` command of the menu path built from `$prefix`, `$grub_cpu` and `$net_default_mac`. Catches a `grub.cfg` that GRUB reads as anything but one `configfile` of the menu path: a second command, a quoting that makes the path literal text rather than GRUB's variables, or a block."""
    var script = read(GRUB_CFG)
    assert_equal(len(script.commands), 1)
    var command = script.commands[0].copy()
    assert_false(Bool(command.block))
    assert_equal(len(command.words), 2)
    assert_equal(command.words[0].text().value(), "configfile")
    var parts = command.words[1].parts.copy()
    assert_equal(len(parts), 5)
    assert_true(parts[0] == Part.variable("prefix"))
    assert_true(parts[1] == Part.literal(String("/", MENU_DIR, "/")))
    assert_true(parts[2] == Part.variable("grub_cpu"))
    assert_true(parts[3] == Part.literal("/"))
    assert_true(parts[4] == Part.variable("net_default_mac"))


def _expect_lists(got: List[List[String]], want: List[List[String]], what: String) raises:
    """That the lists of words `got` and `want` are the same."""
    assert_equal(len(got), len(want), what)
    for i in range(len(want)):
        assert_equal(len(got[i]), len(want[i]), what)
        for j in range(len(want[i])):
            assert_equal(got[i][j], want[i][j], what)


def _words(*items: String) -> List[String]:
    """The words `items`."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def test_each_install_menu_reads_as_one_entry_booting_its_platform_with_its_seed() raises:
    """Proves GRUB reads each install menu as no wait and one entry that boots its platform's kernel and initrd with the URL of the ISO and the seed of the MAC as one argument each, on port 80 and on another port. Catches a wait, a second entry, a kernel or initrd of another platform or server, a kernel argument split in two (the `;` of `ds=nocloud;s=` unescaped would end the `linux` command there), or one argument too many or too few."""
    var ports = List[Int]()
    ports.append(80)
    ports.append(8080)
    var platforms = LinuxPlatform.ALL()
    for q in range(2):
        var host = String("192.0.2.10")
        if ports[q] != 80:
            host = String("192.0.2.10:", ports[q])
        for p in range(2):
            var platform = platforms[p]
            var what = String(platform, " on ", ports[q])
            var text = install_menu(server_on(ports[q]), platform, iso(platform), _mac())
            var script = read(text)
            var title = String("Install Ubuntu 26.04 and hostkeeper (", platform, ")")
            var top = List[List[String]]()
            top.append(_words("set", "timeout=0"))
            top.append(_words("set", "default=0"))
            top.append(_words("menuentry", title))
            _expect_lists(_spelled(script, script.commands), top, what)
            assert_false(Bool(script.commands[0].block), what)
            assert_false(Bool(script.commands[1].block), what)
            var block = script.block_of(script.commands[2])
            var entry = block.value().copy()
            var inside = List[List[String]]()
            inside.append(
                _words(
                    "linux",
                    String("(http,", host, ")/vmlinuz-", platform),
                    "ip=dhcp",
                    String("url=http://", host, "/", iso(platform).as_str()),
                    "autoinstall",
                    String("ds=nocloud;s=http://", host, "/seed/", NODE_MAC, "/"),
                )
            )
            inside.append(_words("initrd", String("(http,", host, ")/initrd-", platform)))
            _expect_lists(_spelled(script, entry), inside, what)
            for e in range(len(entry)):
                assert_false(Bool(entry[e].block), what)


def test_the_local_disk_menu_reads_as_one_entry_that_exits() raises:
    """Proves GRUB reads the local-disk menu as no wait and one entry whose one command is `exit`. Catches a local-disk menu that GRUB reads as a wait, a second entry, or anything but `exit`."""
    var script = read(LOCAL_DISK_MENU)
    var top = List[List[String]]()
    top.append(_words("set", "timeout=0"))
    top.append(_words("set", "default=0"))
    top.append(_words("menuentry", "Boot the local disk"))
    var texts = List[List[String]]()
    for i in range(len(script.commands)):
        texts.append(script.commands[i].texts())
    _expect_lists(texts, top, "the local-disk menu")
    var block = script.block_of(script.commands[2])
    var entry = block.value().copy()
    assert_equal(len(entry), 1)
    var exit_words = entry[0].texts()
    assert_equal(len(exit_words), 1)
    assert_equal(exit_words[0], "exit")
    assert_false(Bool(entry[0].block))


def _grub_error(text: String) raises -> String:
    """The refusal `read` gives `text`; raises when it is read."""
    try:
        _ = read(text)
    except e:
        return String(e)
    raise Error(String("read: ", _quote_text(text)))


def _read_texts(text: String) raises -> List[List[String]]:
    """The words of each command of `text`, which hold no variable."""
    var script = read(text)
    var out = List[List[String]]()
    for i in range(len(script.commands)):
        out.append(script.commands[i].texts())
    return out^


def test_the_grub_reader_splits_an_unescaped_semicolon_and_refuses_what_it_does_not_model() raises:
    """Proves the reader splits an unescaped `;` as GRUB does, reads each quoting rule as GRUB does, and refuses with its exact message whatever it does not model. Catches a reader too lenient to judge the menus: one that joins what GRUB splits, or reads some other way what it does not model."""
    var split = List[List[String]]()
    split.append(_words("linux", "k", "ds=nocloud"))
    split.append(_words("s=http://seed.example/"))
    _expect_lists(_read_texts("linux k ds=nocloud;s=http://seed.example/\n"), split, "an unescaped semicolon")
    var quoting = List[List[String]]()
    quoting.append(_words("echo", "a;b $x", 'c$d " \\ \\q', "e f", "", "", "gh"))
    quoting.append(_words("x#y"))
    _expect_lists(
        _read_texts("echo 'a;b $x' \"c\\$d \\\" \\\\ \\q\" e\\ f \"\" '' g\\\nh # a comment\nx#y\n"),
        quoting,
        "the quoting rules",
    )
    var variables = read('echo "${a}-$b_1" $c/d\n')
    var parts = variables.commands[0].words[1].parts.copy()
    assert_equal(len(parts), 3)
    assert_true(parts[0] == Part.variable("a"))
    assert_true(parts[1] == Part.literal("-"))
    assert_true(parts[2] == Part.variable("b_1"))
    assert_equal(variables.commands[0].words[2].spelled(), "${c}/d")
    assert_false(Bool(variables.commands[0].words[1].text()))
    var texts = List[String]()
    var errors = List[String]()
    texts.append("echo 'a\n")
    errors.append("an unterminated '...'")
    texts.append('echo "a\n')
    errors.append('an unterminated "..."')
    texts.append('echo "a\\')
    errors.append('an unterminated "..."')
    texts.append("echo a\\")
    errors.append("a \\ at the end of the text")
    texts.append("menuentry x {\n")
    errors.append("a { block with no }")
    texts.append("}\n")
    errors.append("a } with no {")
    texts.append("echo }\n")
    errors.append("a } in the middle of a command")
    texts.append("echo {\n}\n")
    errors.append("a { block that does not follow menuentry")
    texts.append("echo a | b\n")
    errors.append("the metacharacter '|' is not read")
    texts.append("echo a > b\n")
    errors.append("the metacharacter '>' is not read")
    texts.append("if true; then exit; fi\n")
    errors.append('the reserved word "if" is not read')
    texts.append("echo ${}\n")
    errors.append("an empty ${}")
    texts.append("echo ${a\n")
    errors.append("'\\n' in a ${...} variable name")
    texts.append("echo ${a")
    errors.append("an unterminated ${...}")
    texts.append("echo $ x\n")
    errors.append("a $ with no variable name")
    for i in range(len(texts)):
        assert_equal(_grub_error(texts[i]), errors[i], _quote_text(texts[i]))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
