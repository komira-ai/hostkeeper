# hostkeeper_pxe

The network-install tool `pxe` in Mojo: the port of the Rust crate `hostkeeper-pxe` (`crates/hostkeeper-pxe`) with every test of
it, step H27 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the one a release ships; this
package is built and tested beside it. Every module is imported by its path (`from hostkeeper_pxe.platform import BootPlatform`),
and is named after its Rust file.

A run of `serve` reads the answer set from the coordinator once for every answer, binds the DHCP, TFTP and HTTP sockets (and the
proxyDHCP socket in proxy mode), and serves from fixed lanes of threads: a listener per socket and sixteen workers, with no pool
that grows. A datagram or a connection that finds no idle worker is dropped, as a packet lost on the network is. The update hook
is what hostkeeper's daemon runs as `pxe update-hook <step> [<staged release>] --params <file>`: each step except `verify` holds an
exclusive lock on the boot directory, and a failure prints `pxe <step>: <text>` on standard error and one JSON report line on
standard output, and exits 1 (failure), 75 (deferred) or 0.

## Modules

The fetch, the seal and the checks of a release:

- `platform`: `BootPlatform` (`linux-arm64`, `linux-x86_64`) with its deb and UEFI architecture names.
- `copy`, `download`: a stream copied into a writer, counted and hashed, stopped at its cap; one HTTPS GET into it.
- `attest`: one asset's attestation, checked as the daemon checks a package's.
- `netboot`: `netboot.json`, read for the platforms a fetch asks for.
- `seal`: `seal.json`, the last file the fetch writes.
- `serve_sealed`: the seal check at the start of `serve` (the Rust `serve/sealed.rs`): every file of the seal opened, measured
  and kept open.
- `iso`, `deb`: the readers of an ISO 9660 image (Rock Ridge) and of a deb.
- `fetch`: the fetch of a release's boot sets into a directory, and the seal.
- `privilege`: the privilege drop of `serve`.
- `settings`: the settings file (`pxe.toml`) expanded into flags.
- `trust`: `read_trusted` and `check_dir` of crates/hostkeeper-config: a file the host trusts.

The serve, each header naming its Rust file:

- `serve` (`serve.rs`): `serve_with`, the run and what the seeds are made from.
- `serve_flags` (`ServeFlags` of `cli.rs`): the flags of `serve`, declared once, with their value checks; the command line, the
  settings file's `[serve]` table and the unit's `ExecStart` are all read by it.
- `serve_server` (`server.rs`): what the DHCP, TFTP and HTTP workers answer from; `serve_dhcp`, `serve_tftp`, `serve_http`
  (`dhcp.rs`, `tftp.rs`, `http.rs`); `serve_sockets` (`sockets.rs`); `serve_notify` (`notify.rs`).
- `serve_inventory` (`inventory.rs`): the coordinator's records and pending requests; `serve_answers` (`answers.rs`): the answer
  set made from them; `serve_platforms` (`platforms.rs`); `serve_log` (`log.rs`).
- `volume` (`volume.rs`): the seed volume, an ISO 9660 image with Rock Ridge names; `repositories` (`repositories.rs`): the
  `--repositories` directory.
- `serve_pool`, `serve_sys` and `serve_text` are what Rust's runtime and `str` bring.

The update hook:

- `hook`: `run` and `run_reconcile`, which read the params file and run a step, and the exit status.
- `hook_steps`: `cutover`, `reconcile`, `verify`, `rollback`, `cleanup` and `uninstall`; `hook_prepare`: `prepare` with the
  host's fetch, the CA bundle and the daemon config.
- `hook_host`: `Host`, `Failure`, the `BootFetch` port and `FetchJob`; `hook_systemctl`: the `Systemctl` port and the host's
  `systemctl`; `hook_boot`, `hook_lock`: the boot directory's files (the `current` link) and its lock.
- `hook_params`, `hook_paramsfile`, `hook_args`: the params of a step, the params file, and the command line (the words of the
  eight steps).
- `hook_flags`: what the hook and the command line share of `cli.rs`: the defaults of `[prepare]`, `release_url`, `one_line` and
  the `[prepare]` flags.

The command line and `seed-image`:

- `cli` (`cli.rs`): the program `pxe` over komira's `cli_flags`: `program` (the verbs `serve`, `seed-image` and `update-hook`),
  `run` and `main_with` (the exit status, the standard output and the standard error of a command line), `main_process` (what
  the program's `main` forwards to: the process's streams and systemd's `NOTIFY_SOCKET`, the one thing read from the
  environment), and `parse_serve_line`, which the unit's `ExecStart` is checked with. The settings file's `[serve]` table is
  expanded into flags after the command line's, so the one parser of `serve`'s flags (`serve_flags`) reads both.
- `seed_image_flags`, `seed_image` (`seed_image.rs`): the flags of `seed-image` and the seed volume written for one recorded
  machine, an image labelled `CIDATA` that holds `user-data`, `meta-data` and the platform's deb.
- `cli_kit`, `seed_image_kit`: the harnesses of the command line's tests (a serve that records its flags, a hook host, a run's
  files for `seed-image`).

The program is the target `pxe` (`main/pxe_main.mojo`, which only forwards its arguments to `main_process`); the release keeps
shipping the static Rust `pxe`.

Test doubles and harnesses, shipped in the library as other packages ship their fakes (`cli_kit` and `seed_image_kit`, above, are two):

- `testing`, `testing_bundle`, `testing_deb`, `testing_iso`, `testing_release`: the test doubles and builders of
  `crates/hostkeeper-pxe/src/testing`: the network, `gh`, a deb, an ISO and a whole release, made in memory.
- `serve_fake`, `serve_kit` (`serve/tests/fake.rs`, `kit.rs`): the fake coordinator and the harness of a run of `serve`;
  `hook_kit` (`hook/tests/kit.rs`): `FakeSystemctl`, the fetch doubles, `Setup`, `Ended` and `seal_dir`.

Private: `_sys` (the file layer where hostkeeper_steps' has no call: a read at an offset, a file made new, a strict removal of
a tree), `_text` and `_json_edit` (what Rust's `str` has that Mojo's `String` has not, and the edits of a `JsonValue` object).

Where the port differs from the Rust, a module's header says so. The decisions that recur:

- A trait object or a closure is a trait and a type parameter (`download[T: Transport, W: ByteSink]`, `Host[S: Systemctl, F:
  BootFetch]`), a Rust `Read` and `Write` are the traits `Source` and `ByteSink` of `copy`, and an error enum is one struct with a
  `kind` whose `write_to` writes the Rust `Display`, word for word.
- A `Result<(), Failure>` is `raises Failure`; the exit status is an `Int`; the two output streams are `Some[Writer]`.
- The file layer is hostkeeper_steps' `_sys` and its `IoError` (the Rust `io::Error`).
- Cryptography is komira's `crypto`, archives are komira's `tar`, and the codecs are komira's `zlib` (gzip) and `compression`
  (zstd and xz): no code of the package decodes a compressed stream or hashes. The codecs decode a buffer, so `deb` reads the
  body of a `data.tar` member whole (at most 256 MiB) where the Rust streams it; the xz codec needs `liblzma.so.5` at run time.
- An ISO is read by offset (`pread`), so an `ExtentReader` shares no file position with its `Iso`.
- A step ends with `Lock.hold()` where Rust's `_lock` binding lives to the end of the function: Mojo destroys a value after its
  last use. komira's `Step.parse` knows five of the eight steps, so `hook_args` maps all eight words; komira's `StepReport` is
  the Rust `Report`.

## Examples

A platform is read from its spelling, and carries the architecture names Ubuntu's files use:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe.platform import BootPlatform

var platform = BootPlatform.parse("linux-x86_64")
assert_equal(platform.deb_arch(), "amd64")
assert_equal(platform.efi_arch(), "x64")
var refused = String()
try:
    _ = BootPlatform.parse("macos-arm64")
except e:
    refused = String(e)
assert_equal(refused, '"macos-arm64" is not a platform with a boot set: linux-x86_64 or linux-arm64')
```

A stream is copied into a writer, counted and hashed in the same pass, and stopped one byte past its cap:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe.copy import BytesSink, BytesSource, copy

var body = List[UInt8]()
for b in String("boot file").as_bytes():
    body.append(b)
var boot_out = BytesSink()
var source = BytesSource(body.copy())
var measured = copy(source, boot_out, 100)
assert_equal(measured.bytes, UInt64(9))
assert_equal(len(boot_out.data), 9)
var again = BytesSource(body.copy())
var refused = String()
try:
    _ = copy(again, boot_out, 4)
except e:
    refused = String(e)
assert_equal(refused, "more than 4 bytes")
```

The settings file's tables become the flags of the command, a key of another table is refused by name:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_pxe.settings import parse

var settings = parse('[serve]\nmode = "router"\nuser-id = 65534\n')
assert_equal(len(settings.serve), 4)
assert_equal(settings.serve[0], "--mode")
assert_equal(settings.serve[3], "65534")
var refused = String()
try:
    _ = parse('mode = "proxy"\n')
except e:
    refused = e.message
assert_equal(refused, 'key "mode" is not a table of this file: only [serve] and [prepare]')
```


A seed volume holds the seed and the deb under the names the installer opens, and its volume label is `CIDATA`; the size of a
file in it is refused at 4 GiB:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe.volume import SECTOR, sectors, size_of

assert_equal(SECTOR, 2048)
assert_equal(sectors(UInt32(1)), UInt32(1))
assert_equal(sectors(UInt32(2048)), UInt32(1))
assert_equal(sectors(UInt32(2049)), UInt32(2))
var refused = String()
try:
    _ = size_of("hostkeeper.deb", UInt64(1) << 32)
except e:
    refused = String(e)
assert_equal(refused, "hostkeeper.deb is 4294967296 bytes: a seed volume holds files under 4 GiB")
```

The one platform has three spellings, and each keeps its architecture:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe_seed.inputs import LinuxPlatform
from hostkeeper_pxe.serve_platforms import has_platform, loaders_of

var sealed = List[LinuxPlatform]()
sealed.append(LinuxPlatform.ARM64)
assert_true(has_platform(sealed, LinuxPlatform.ARM64))
assert_true(not has_platform(sealed, LinuxPlatform.X86_64))
assert_equal(loaders_of(LinuxPlatform.ARM64).grub, "hostkeeper/grubaa64.efi")
```

An address flag is `<IPv4 address>:<port>`, as Rust's `SocketAddrV4` reads it, and a text that is not one is refused:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe.serve_flags import socket_v4

var address = socket_v4("0.0.0.0:67")
assert_true(Bool(address))
assert_equal(Int(address.value().port), 67)
assert_true(not Bool(socket_v4("0.0.0.0")))
assert_true(not Bool(socket_v4("0.0.0.0:99999")))
```


The words of the eight steps are read by the hook's command line, and `prepare` alone takes the staged release directory:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_hook import Step
from hostkeeper_pxe.hook_args import ArgsError, parse_invocation

var args = List[String]()
args.append("prepare")
args.append("/var/lib/hostkeeper/staged")
args.append("--params")
args.append("/run/params.toml")
var invocation = parse_invocation(args)
assert_true(invocation.step == Step.PREPARE)
assert_equal(invocation.artifact.value(), "/var/lib/hostkeeper/staged")
var refused = String()
var verify = List[String]()
verify.append("verify")
verify.append("/staged")
try:
    _ = parse_invocation(verify)
except e:
    refused = String(e)
assert_equal(refused, 'unexpected argument "/staged"')
```

A step runs against a boot directory: `cutover` points `current` at the prepared version and restarts the unit, and a version
that was not prepared is refused before anything is changed (the run is over the test kit's doubles, in the scratch directory):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_hook import Class, Outcome, Step
from hostkeeper_pxe.hook_kit import FakeSystemctl, Setup, none, plain, some, strings

var setup = Setup.new("readme-cutover")
setup.versions(strings("1.2.3"))
var systemctl = FakeSystemctl()
plain(setup, Step.CUTOVER, setup.params(some("1.2.3"), none(), ""), systemctl).succeeded()
assert_equal(setup.current().value(), "1.2.3")
assert_equal(systemctl.called()[0], "restart pxe.service")
var refused = plain(setup, Step.CUTOVER, setup.params(some("9.9.9"), none(), ""), systemctl)
var detail = refused.refused(Outcome.FAILURE, Class.RELEASE, "not_prepared")
assert_true(detail.endswith("is not a directory: the version was not prepared"))
```

The program answers `--version` with its name and version, a verb that is gone exits 2 with the parser's words on standard error,
and a `serve` line is read with the parser the program runs with (the settings file's flags come after the line's):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_pxe.cli import VERSION, main_with, parse_serve_line

var out = String()
var err = String()
var version = List[String]()
version.append("--version")
assert_equal(main_with(version, None, out, err), 0)
assert_equal(out, String("pxe ", VERSION, "\n"))
var gone = List[String]()
gone.append("fetch")
assert_equal(main_with(gone, None, out, err), 2)
assert_true("unrecognized subcommand 'fetch'" in err)
var line = List[String]()
line.append("serve")
line.append("--dir")
line.append("/var/lib/pxe/current")
line.append("--archive")
line.append("x")
var refused = String()
try:
    _ = parse_serve_line(line, List[String]())
except e:
    refused = String(e)
assert_equal(refused, "unexpected argument '--archive' found")
```
