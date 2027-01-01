# =============================================================================
# test_macos_stage.mojo -- `stage` of the `macos-pkg` installer against a fake Mac: what it keeps, what it refuses and with
# which reason, and that it touches nothing of the host and runs no installer.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/macos_pkg/stage.rs (the tests of `stage`, under the same names; the tests of
# `Order::of` and `announces` are in `test_macos_order.mojo`); the stage test of `host_errors.rs`
# that can run here is in `test_macos_host_errors.mojo`.
#
# `every_macos_pkg_failure_reads_as_the_repository_failure_of_its_token` is `test_a_pkg_failure_is_this_installers_with_the_same_token_and_detail`
# of `test_repo_outcome.mojo`: the Mojo `repository_outcome.Failure` is made by `Failure.from_pkg`, which that file tests.
#
# Not ported: nothing.
# Deviations from the Rust: a case table is a loop over a list of names and the case of that number (`_case`).
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.fakes import keeps_mode_bits

from hostkeeper_install._sys import is_file, join, lstat, mkdir_p
from hostkeeper_install.fakes_apt_verbs import is_dir, read_text, write_text
from hostkeeper_install.fakes_mac import (
    Content,
    Fault,
    FakePkg,
    IDENTIFIER,
    SERVICE,
    TRUSTED,
    fingerprint,
    fp,
    job_plist,
    leaf,
    signed_output,
)
from hostkeeper_install.fakes_mac_rig import BOTH, HOME, Rig, home, names, v1
from hostkeeper_install.host import Ids
from hostkeeper_install.macos_record import PkgRecord
from hostkeeper_install.macos_signers import Fingerprint, Signers
from hostkeeper_install.outcome import Class, Failure, Reason
from hostkeeper_install.tools import OUTPUT_MAX, Tool


def _replace(text: String, old: String, new: String) -> String:
    return String(text.replace(old, new))


def _no_install_ran(rig: Rig) raises:
    assert_equal(len(rig.mac.calls_of(Tool.INSTALLER)), 0)
    assert_equal(len(rig.mac.calls_of(Tool.LAUNCHCTL)), 0)


def _refusal(rig: Rig, order_version: String = "1.0") raises -> Failure:
    """The failure `stage` refuses the rig's package `svc-1.0` with; raises when it is staged."""
    var tried = rig.try_stage(rig.order_run(order_version, BOTH()), "svc-1.0")
    if not tried.failure:
        raise Error("taken: stage staged the package")
    return tried.failure.value().copy()


def _mode(path: String) raises -> Int:
    return lstat(path).value().mode & 0o777


def _stage_accepts(pkg: FakePkg, name: String) raises:
    var rig = Rig(name)
    var order = rig.order_run("1.0", BOTH())
    var expected_info = pkg.package_info_text()
    rig.mac.add(pkg.copy())
    var dir = rig.stage(order, "svc-1.0")
    var found = names(dir)
    assert_equal(len(found), 3)
    assert_equal(found[0], "artifact")
    assert_equal(found[1], "macos-pkg")
    assert_equal(found[2], "tree")
    assert_equal(read_text(join(dir, "artifact")), "fake-pkg:svc-1.0")
    assert_equal(_mode(join(dir, "artifact")), 0o400)
    assert_equal(_mode(join(dir, "macos-pkg")), 0o700)
    assert_equal(_mode(join(dir, "macos-pkg/PackageInfo")), 0o400)
    assert_equal(_mode(join(dir, "macos-pkg/Bom")), 0o400)
    var meta = names(join(dir, "macos-pkg"))
    assert_equal(len(meta), 3)
    assert_equal(meta[0], "Bom")
    assert_equal(meta[1], "PackageInfo")
    assert_equal(meta[2], "artifact.pkg")
    assert_equal(
        lstat(join(dir, "macos-pkg/artifact.pkg")).value().inode,
        lstat(join(dir, "artifact")).value().inode,
    )
    assert_equal(read_text(join(dir, "macos-pkg/PackageInfo")), expected_info)
    assert_equal(read_text(join(dir, "macos-pkg/Bom")), "fake-bom:svc-1.0")
    var tree = join(dir, "tree")
    assert_equal(read_text(join(tree, "Library/Application Support/svc/svc")), "program svc 1.0")
    assert_equal(read_text(join(tree, "Library/Application Support/svc/old/legacy")), "legacy")
    assert_true(
        read_text(join(tree, "Library/LaunchDaemons/svc.worker.plist")).find("<string>svc.worker</string>").or_else(-1) >= 0
    )
    var verbs = rig.mac.verbs_of(Tool.PKGUTIL)
    assert_equal(len(verbs), 2)
    assert_equal(verbs[0], "--check-signature")
    assert_equal(verbs[1], "--expand-full")
    assert_equal(rig.mac.calls_of(Tool.PKGUTIL)[0][1], join(rig.downloads, "svc-1.0.pkg"))
    assert_equal(len(rig.mac.calls_of(Tool.LSBOM)), 1)
    _no_install_ran(rig)
    assert_equal(rig.snapshot(), "")
    assert_equal(rig.records.count(), 0)


# Proves stage of a component package keeps the artifact (0400), the tree and the two meta files (0400 in a 0700 directory) with
# the .pkg name a hard link of the artifact, runs only the signature check, the expansion and the Bom listing, and touches no
# host file or record. Catches a staged version missing its artifact, tree or meta files, a kept file that is writable or
# readable by another user (the `.pkg` holds every file of the package, a secret included), or a tool run that installs or
# fetches.
def test_stage_of_a_component_package_keeps_the_artifact_the_tree_and_the_two_meta_files() raises:
    _stage_accepts(v1(), "stage-component")


# Proves stage of a product archive with one component keeps the same files, its extra entries dropped. Catches a product
# archive's component not being found, or its extra entries being kept.
def test_stage_of_a_product_archive_with_one_component_keeps_the_same_files() raises:
    var pkg = v1().as_product()
    pkg.extras = ["Resources"]
    _stage_accepts(pkg, "stage-product")


# Proves a package signed by the second signer of a rotation is accepted. Catches only the first signer of the file being
# honoured.
def test_stage_accepts_a_package_signed_by_the_second_signer_of_a_rotation() raises:
    var rig = Rig("stage-rotation")
    var list = List[Fingerprint]()
    list.append(fingerprint(fp("7e")))
    list.append(fingerprint(leaf()))
    rig.signers = Signers.new(list^)
    rig.mac.add(v1())
    _ = rig.stage(rig.order_run("1.0", BOTH()), "svc-1.0")


# Proves a signature that is not trusted is a signature failure of class environment, with nothing expanded and only the signature
# check run. Catches a package whose leaf is not a configured signer, whose chain the Mac does not trust, or that is unsigned
# being expanded or installed; a signer match against an intermediate certificate instead of the leaf.
def test_stage_refuses_a_signature_it_does_not_trust_and_expands_nothing() raises:
    var checks = List[String]()
    var codes = List[Int]()
    var signer = List[String]()
    codes.append(1)
    checks.append('Package "svc.pkg":\n   Status: no signature\n')
    signer.append("")
    codes.append(1)
    checks.append(signed_output(leaf(), "signed by a certificate that is not trusted"))
    signer.append("")
    codes.append(0)
    checks.append(signed_output(leaf(), "signed by a certificate that is untrusted"))
    signer.append("")
    codes.append(0)
    checks.append(signed_output(fp("7e"), TRUSTED))
    signer.append("")
    codes.append(0)
    checks.append(signed_output(leaf(), TRUSTED))
    signer.append(fp("11"))
    codes.append(0)
    checks.append('Package "svc.pkg":\n')
    signer.append("")
    codes.append(0)
    checks.append("Package:\n   Status: signed by a certificate trusted by macOS\n")
    signer.append("")
    for i in range(len(checks)):
        var rig = Rig("stage-signature")
        if signer[i].byte_length() > 0:
            var list = List[Fingerprint]()
            list.append(fingerprint(signer[i]))
            rig.signers = Signers.new(list^)
        rig.mac.add(v1().with_check(codes[i], checks[i]))
        var tried = rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0")
        assert_true(Bool(tried.failure), String(i))
        var err = tried.failure.value().copy()
        assert_true(err.reason() == Reason.SIGNATURE, String(i) + ": " + String(err))
        assert_true(err.reason().class_of() == Class.ENVIRONMENT, String(i))
        assert_equal(len(names(tried.staging)), 0)
        var calls = rig.mac.calls()
        assert_equal(len(calls), 1)
        assert_equal(calls[0].args[0], "--check-signature")
        assert_equal(rig.snapshot(), "")
        assert_equal(rig.records.count(), 0)


# Proves a leaf no signer names is reported with its fingerprint. Catches the signature error hiding which fingerprint the
# package was signed by.
def test_a_leaf_no_signer_names_is_reported_with_its_fingerprint() raises:
    var rig = Rig("stage-leaf")
    rig.mac.add(v1().with_check(0, signed_output(fp("7e"), TRUSTED)))
    var tried = rig.try_stage(rig.order("1.0"), "svc-1.0")
    assert_equal(
        tried.failure.value().detail(),
        "the leaf certificate " + fp("7e") + " is none of the host's signers",
    )


# Proves an identifier another service records is refused as package_conflict before any tool runs. Catches a second service's
# package with the same identifier being staged, and any tool running before that check.
def test_stage_refuses_an_identifier_another_service_records() raises:
    var rig = Rig("stage-conflict")
    rig.records.set("other", PkgRecord.new(IDENTIFIER, "3.0"))
    rig.mac.add(v1())
    var tried = rig.try_stage(rig.order("1.0"), "svc-1.0")
    var err = tried.failure.value().copy()
    assert_true(err.reason() == Reason.PACKAGE_CONFLICT)
    assert_equal(err.detail(), "the service other records the package dev.svc.server")
    assert_equal(len(rig.mac.calls()), 0)
    assert_equal(len(names(tried.staging)), 0)


# Proves a service's own record of the identifier is no conflict on its update. Catches a service's own record of the identifier
# being refused as `package_conflict`.
def test_stage_of_a_service_that_records_the_identifier_itself_is_not_a_conflict() raises:
    var rig = Rig("stage-own-record")
    rig.records.set(SERVICE, PkgRecord.new(IDENTIFIER, "0.9"))
    rig.mac.add(v1())
    _ = rig.stage(rig.order_run("1.0", BOTH()), "svc-1.0")


# Proves a record store that cannot be read, or a tool that cannot run or times out, is io_error and not a defect of the package.
# Catches such a failure reported as a defect of the package.
def test_stage_reports_io_error_when_the_records_or_a_tool_fail() raises:
    var rig = Rig("stage-io-records")
    rig.mac.add(v1())
    rig.records.fail_holder(True)
    var tried = rig.try_stage(rig.order("1.0"), "svc-1.0")
    assert_true(tried.failure.value().reason() == Reason.IO_ERROR)

    var tools: List[Tool] = [Tool.PKGUTIL, Tool.PKGUTIL, Tool.PKGUTIL, Tool.LSBOM]
    var verbs: List[String] = ["--check-signature", "--check-signature", "--expand-full", "-p"]
    var spawn: List[Bool] = [True, False, True, True]
    for i in range(len(tools)):
        var each = Rig("stage-io-tools")
        each.mac.add(v1())
        var fault = Fault.spawn() if spawn[i] else Fault.timed_out()
        each.mac.fault(tools[i], [verbs[i]], fault)
        var err = _refusal(each, "1.0")
        assert_true(err.reason() == Reason.IO_ERROR, verbs[i] + ": " + String(err))
        assert_true(err.detail().startswith(tools[i].path()), err.detail())
        _no_install_ran(each)


# Proves an expansion pkgutil could not make is manifest_invalid with pkgutil's words. Catches an expansion `pkgutil` could not
# make being read as a package.
def test_stage_refuses_a_package_pkgutil_cannot_expand() raises:
    var rig = Rig("stage-expand-fails")
    rig.mac.add(v1())
    rig.mac.exit(Tool.PKGUTIL, ["--expand-full"], 1, "Error: invalid xar archive\n")
    var err = _refusal(rig)
    assert_true(err.reason() == Reason.MANIFEST_INVALID)
    assert_equal(err.detail(), "pkgutil --expand-full exited Some(1): Error: invalid xar archive")


def _shape_case(n: Int) raises -> FakePkg:
    var pkg = v1()
    var end = "</installer-gui-script>"
    if n == 0:
        pkg.product = True
        pkg.distribution = Optional[String](
            '<installer-gui-script><pkg-ref id="a">#svc-1.0.pkg</pkg-ref><pkg-ref id="b">#other.pkg</pkg-ref></installer-gui-script>'
        )
    elif n == 1:
        pkg.product = True
        pkg.distribution = Optional[String](
            _replace(pkg.distribution_text(), '<choice id="default"/>', '<choice id="default" start_selected="false"/>')
        )
    elif n == 2:
        pkg.product = True
        pkg.distribution = Optional[String](_replace(pkg.distribution_text(), end, "<script>exit 0</script>" + end))
    elif n == 3:
        pkg.product = True
        pkg.distribution = Optional[String](
            _replace(pkg.distribution_text(), end, '<installation-check script="f()"/>' + end)
        )
    elif n == 4:
        pkg.product = True
        pkg.distribution = Optional[String](
            _replace(pkg.distribution_text(), end, '<volume-check script="f()"/>' + end)
        )
    elif n == 5:
        pkg.product = True
        pkg.distribution = Optional[String](_replace(pkg.distribution_text(), "#svc-1.0.pkg", "#nowhere.pkg"))
    elif n == 6:
        pkg.product = True
        pkg.extras = ["Stray"]
    elif n == 7:
        pkg.package_info = Optional[String](
            _replace(pkg.package_info_text(), 'identifier="dev.svc.server"', 'identifier="dev.other"')
        )
    elif n == 8:
        pkg.package_info = Optional[String](_replace(pkg.package_info_text(), 'version="1.0"', 'version="9.9"'))
    elif n == 9:
        pkg.package_info = Optional[String](
            _replace(pkg.package_info_text(), 'install-location="/"', 'install-location="/Applications"')
        )
    elif n == 10:
        pkg.component_extras = ["Resources"]
    elif n == 11:
        pkg.package_info = Optional[String](
            _replace(pkg.package_info_text(), "<relocate/>", '<relocate><bundle id="a"/></relocate>')
        )
    elif n == 12:
        pkg.package_info = Optional[String](
            _replace(pkg.package_info_text(), "</pkg-info>", '<bundle id="a" path="b"/></pkg-info>')
        )
    elif n == 13:
        pkg.package_info = Optional[String]("<other/>")
    else:
        pkg.package_info = Optional[String]("<pkg-info")
    return pkg^


# Proves each shape defect is manifest_invalid of class release and changes nothing. Catches a package whose shape lets
# `installer` write something other than the `Bom` lists (a second component, a component not selected by default, a
# `Distribution` script or check, an entry beside the component or in it, another identifier or version, another install
# location, a `relocate` of a bundle or a `bundle`) being staged.
def test_stage_refuses_each_shape_defect_as_manifest_invalid_and_changes_nothing() raises:
    for n in range(15):
        var rig = Rig("stage-shape")
        rig.mac.add(_shape_case(n))
        var err = _refusal(rig)
        assert_true(err.reason() == Reason.MANIFEST_INVALID, String(n) + ": " + String(err))
        assert_true(err.reason().class_of() == Class.RELEASE)
        assert_equal(rig.snapshot(), "")
        assert_equal(rig.records.count(), 0)
        _no_install_ran(rig)


# Proves a package carrying scripts (a Scripts archive in its component or beside it, any script element in its PackageInfo, a
# payload-free package with scripts) stages and runs none. Catches a package's scripts examined, refused or run at `stage`.
def test_stage_accepts_a_package_with_scripts_and_runs_none() raises:
    var names_: List[String] = ["preinstall", "postinstall", "preupgrade", "postupgrade"]
    var pkgs = List[FakePkg]()
    var beside = v1().as_product()
    beside.extras = ["Scripts"]
    pkgs.append(beside^)
    var inside = v1()
    inside.component_extras = ["Scripts"]
    pkgs.append(inside^)
    for name in names_:
        var pkg = v1()
        pkg.package_info = Optional[String](
            _replace(pkg.package_info_text(), "<scripts/>", "<scripts><" + name + ' file="./' + name + '"/></scripts>')
        )
        pkgs.append(pkg^)
    var both = v1()
    both.component_extras = ["Scripts"]
    both.script_files = ["postinstall"]
    both.package_info = Optional[String](
        _replace(both.package_info_text(), "<scripts/>", '<scripts><postinstall file="./postinstall"/></scripts>')
    )
    pkgs.append(both^)
    for i in range(len(pkgs)):
        var rig = Rig("stage-scripts")
        rig.mac.add(pkgs[i].copy())
        var tried = rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0")
        if tried.failure:
            raise Error(String(i) + ": " + String(tried.failure.value()))
        assert_true(is_dir(join(tried.staging, "tree")), String(i))
        _no_install_ran(rig)


def _with_entry(path: String, var content: Content, mode: Int, dirs: List[String]) -> FakePkg:
    var pkg = v1()
    for dir in dirs:
        pkg = pkg.put(dir, Content.dir(), 0o755)
    return pkg.put(path, content^, mode)


# Proves the hook program the order names is checked in the package: one that the payload lacks, that is a directory or that is
# not executable is manifest_invalid naming the program, and nothing is staged; an executable regular file stages. Catches a hook
# program that `installer` would install as something other than an executable file.
def test_stage_checks_the_hook_program_the_manifest_names() raises:
    var hook = home("bin/hook")
    var bin: List[String] = [home("bin")]
    var program = "#!/bin/sh\nexit 0\n"
    var pkgs = List[FakePkg]()
    pkgs.append(v1())
    pkgs.append(_with_entry(hook, Content.dir(), 0o755, bin))
    pkgs.append(_with_entry(hook, Content.file(program), 0o644, bin))
    var details: List[String] = [
        hook + " is not a file the package installs",
        hook + " is not a regular file in the package",
        hook + " is not executable in the package",
    ]
    for i in range(3):
        var rig = Rig("stage-hook")
        rig.mac.add(pkgs[i].copy())
        var order = rig.order_run("1.0", BOTH())
        order.hook = Optional[String](hook)
        var tried = rig.try_stage(order, "svc-1.0")
        var err = tried.failure.value().copy()
        assert_true(err.reason() == Reason.MANIFEST_INVALID, String(i) + ": " + String(err))
        assert_equal(err.detail(), details[i])
        assert_equal(rig.snapshot(), "")
        _no_install_ran(rig)
    var ok = Rig("stage-hook-ok")
    ok.mac.add(_with_entry(hook, Content.file(program), 0o755, bin))
    var order = ok.order_run("1.0", BOTH())
    order.hook = Optional[String](hook)
    var tried = ok.try_stage(order, "svc-1.0")
    assert_false(Bool(tried.failure))
    assert_true(is_file(join(join(tried.staging, "tree"), String(hook[byte=1:]))))
    var none = Rig("stage-hook-none")
    none.mac.add(v1())
    assert_false(Bool(none.try_stage(none.order_run("1.0", BOTH()), "svc-1.0").failure))


# Proves the PackageInfo pkgbuild writes is accepted. Catches the `PackageInfo` `pkgbuild` writes (its empty `<relocate/>` and
# `<scripts/>`) being refused, so that no real package could be staged.
def test_stage_accepts_the_package_info_pkgbuild_writes() raises:
    var rig = Rig("stage-pkgbuild-form")
    var pkg = v1()
    var info = pkg.package_info_text()
    assert_true(info.find("<relocate/>").or_else(-1) >= 0 and info.find("<scripts/>").or_else(-1) >= 0, info)
    rig.mac.add(pkg^)
    assert_false(Bool(rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0").failure))


def _payload_case(n: Int, derived: String) raises -> FakePkg:
    var pkg = v1()
    if n == 0:
        pkg.has_lsbom = True
        pkg.lsbom_text = derived + "./Library/Application Support/svc/ghost\t100644\t0\t0\n"
    elif n == 1:
        pkg.has_lsbom = True
        var kept = String()
        for line in derived.split("\n"):
            if String(line).byte_length() > 0 and String(line).find("VERSION").or_else(-1) < 0:
                kept += String(line) + "\n"
        pkg.lsbom_text = kept^
    elif n == 2:
        pkg.has_lsbom = True
        var lines = derived.split("\n")
        pkg.lsbom_text = derived + String(lines[1]) + "\n"
    elif n == 3:
        pkg.has_lsbom = True
        pkg.lsbom_text = "garbage\n"
    elif n == 4:
        pkg.has_lsbom = True
        pkg.lsbom_code = 1
    elif n == 5:
        pkg.has_lsbom = True
        pkg.lsbom_text = String("x") * OUTPUT_MAX
    elif n == 6:
        pkg = _with_entry(home("f"), Content.file("x"), 0o4755, List[String]()).bom_mode(home("f"), 0o755)
    elif n == 7:
        pkg = _with_entry(home("f"), Content.file("x"), 0o4755, List[String]())
    elif n == 8:
        pkg = _with_entry(home("f"), Content.file("x"), 0o2755, List[String]())
    elif n == 9:
        pkg = _with_entry(home("tmp"), Content.dir(), 0o1755, List[String]())
    elif n == 10:
        pkg = _with_entry(home("f"), Content.file("x"), 0o664, List[String]())
    elif n == 11:
        pkg = _with_entry(home("f"), Content.file("x"), 0o646, List[String]())
    else:
        pkg = _with_entry(home("pipe"), Content.fifo(), 0o644, List[String]())
    return pkg^


# Proves each payload defect is manifest_invalid and changes nothing. Catches a payload the `Bom` does not describe, or an entry
# a service's package may not install (setuid, setgid, sticky, group or other writable, a fifo), being staged.
def test_stage_refuses_each_payload_defect_as_manifest_invalid_and_changes_nothing() raises:
    var probe = Rig("stage-bom-text")
    var derived = probe.mac.bom_listing(v1())
    # The set-id and sticky cases need a file system that keeps those bits (a farm Mac drops them, so the package the case builds is
    # a plain one there): each is run where the bit is kept, and says it is not where it is dropped.
    var suid = keeps_mode_bits(probe.base, 0o4755)
    var sgid = keeps_mode_bits(probe.base, 0o2755)
    var sticky = keeps_mode_bits(probe.base, 0o1755)
    for n in range(13):
        if (n == 6 or n == 7) and not suid:
            continue
        if n == 8 and not sgid:
            continue
        if n == 9 and not sticky:
            continue
        var rig = Rig("stage-payload")
        rig.mac.add(_payload_case(n, derived))
        var err = _refusal(rig)
        assert_true(err.reason() == Reason.MANIFEST_INVALID, String(n) + ": " + String(err))
        assert_equal(rig.snapshot(), "")
        _no_install_ran(rig)


# Proves the paths of a package are its own to choose: files under /usr/local, in another service's directory and a plist of a
# job the order does not run stage. Catches a layout rule held against a service's package.
def test_stage_accepts_a_payload_at_any_path() raises:
    var pkgs = List[FakePkg]()
    var usr: List[String] = ["/usr", "/usr/local", "/usr/local/bin"]
    pkgs.append(_with_entry("/usr/local/bin/tool", Content.file("x"), 0o755, usr))
    var other: List[String] = ["/Library/Application Support/other"]
    pkgs.append(_with_entry("/Library/Application Support/other/f", Content.file("x"), 0o644, other))
    pkgs.append(_with_entry("/Library/LaunchDaemons/extra.plist", Content.file("x"), 0o644, List[String]()))
    for i in range(len(pkgs)):
        var rig = Rig("stage-any-path")
        rig.mac.add(pkgs[i].copy())
        var tried = rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0")
        if tried.failure:
            raise Error(String(i) + ": " + String(tried.failure.value()))
        assert_true(is_dir(join(tried.staging, "tree")))
        _no_install_ran(rig)


# Proves an entry of another group or another owner is refused. Catches an entry of a group other than `wheel` or `admin`, or
# one not owned by root, being staged (the rig's accounts make the test user's own files such an entry).
def test_stage_refuses_an_entry_of_another_group_or_another_owner() raises:
    var group = Rig("stage-owner", 1, 2, 0)
    group.mac.add(v1())
    var err = _refusal(group)
    assert_true(err.reason() == Reason.MANIFEST_INVALID)
    assert_true(err.detail().find("neither wheel nor admin").or_else(-1) >= 0, err.detail())
    var owner = Rig("stage-owner", 0, 1, 1)
    owner.mac.add(v1())
    var other = _refusal(owner)
    assert_true(other.reason() == Reason.MANIFEST_INVALID)
    assert_true(other.detail().find("not root").or_else(-1) >= 0, other.detail())


def _job_case(n: Int) -> FakePkg:
    var program = String(HOME) + "/svc"
    if n == 0:
        return v1().without("/Library/LaunchDaemons/svc.worker.plist")
    if n == 1:
        return v1().plist("svc.worker", job_plist("other", program, Optional[Bool](True)))
    if n == 2:
        return v1().plist("svc.worker", job_plist("svc.worker", home("missing"), Optional[Bool](True)))
    return v1().plist("svc.worker", "not a property list")


# Proves each job defect is manifest_invalid and changes nothing. Catches a `run` label whose job plist is missing, has another
# `Label` or runs a program the payload lacks being staged.
def test_stage_refuses_each_job_defect_as_manifest_invalid_and_changes_nothing() raises:
    for n in range(4):
        var rig = Rig("stage-job")
        rig.mac.add(_job_case(n))
        var err = _refusal(rig)
        assert_true(err.reason() == Reason.MANIFEST_INVALID, String(n) + ": " + String(err))
        assert_equal(rig.snapshot(), "")
        _no_install_ran(rig)


# Proves a job plist needs no Disabled key: one that is absent, false or true stages. Catches a job refused for its `Disabled`
# key.
def test_stage_accepts_a_job_whatever_its_disabled_key() raises:
    var program = String(HOME) + "/svc"
    var keys: List[Optional[Bool]] = [None, Optional[Bool](False), Optional[Bool](True)]
    for key in keys:
        var rig = Rig("stage-job-disabled")
        rig.mac.add(v1().plist("svc.worker", job_plist("svc.worker", program, key)))
        assert_false(Bool(rig.try_stage(rig.order_run("1.0", BOTH()), "svc-1.0").failure))


# Proves a staging directory that already holds a name stage writes is io_error. Catches a staging directory that already holds a
# name `stage` writes (or a failed copy) being reported as a success.
def test_stage_reports_io_error_when_the_staging_directory_cannot_take_its_files() raises:
    var occupied: List[String] = ["macos-pkg", "tree", "artifact"]
    for i in range(len(occupied)):
        var rig = Rig("stage-io-staging")
        rig.mac.add(v1())
        var staging = join(rig.packages, "staging")
        mkdir_p(join(staging, occupied[i]))
        if occupied[i] == "tree":
            write_text(join(join(staging, "tree"), "occupied"), "x")
        var failed = False
        var artifact = rig.artifact("svc-1.0")
        var order = rig.order_run("1.0", BOTH())
        try:
            rig.pkg().stage(order, artifact, staging)
        except e:
            failed = True
            assert_true(e.reason() == Reason.IO_ERROR, occupied[i])
        assert_true(failed, occupied[i])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
