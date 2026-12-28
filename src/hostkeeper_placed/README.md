# hostkeeper_placed

The host's record of what the daemon installed, in Mojo: the port of the Rust crate `hostkeeper-placed`
(`crates/hostkeeper-placed`), step H17 of [the design page](../../docs/design/mojo-hostkeeper.md). The Rust crate stays the
one a release ships; this package is built and tested beside it, and the switch is a later step. Every module is imported by
its path (`from hostkeeper_placed.store import Store`).

The daemon keeps each service's `current` and `previous` links in its package directory, and `placed.json`, which records
each installed service's installer and its enablement links and the tombstone of a service being uninstalled. A package
manager puts a package's files where they belong; nothing here links a package into the system, and the paths an earlier
release linked are only ever taken away. Nothing here reads a clock.

- `roots`: the directories the package works in (`Roots`, `PackageDirs`; `Roots.linux()` is `/var/lib/hostkeeper`,
  `/etc/systemd/system`, `/var/lib/hostkeeper/packages`).
- `fs`: the filesystem port every read and write goes through (`Fs`, `FileKind`) and `RealFs`, which reads and writes every
  path under a root (`/` on a host, a scratch directory in a test).
- `store`: `placed.json` (`PlacedRecord`, `InstalledEntry`, `Tombstone`, `Store`): read, validated, and written as a temporary
  file, an `fsync`, a rename and an `fsync` of the directory. A key this release does not know, at the top level, in an entry
  or in a tombstone, is kept and written back; the bytes are serde_json's pretty layout.
- `lock`: `PlacedLock`, the exclusive `flock` on `placed.lock` that every writer of `placed.json` holds around its read and
  write (`Placer.lock`).
- `placer`: `Placer`, the switch of `current` and `previous` (`previous` first, each link made under a temporary name and
  renamed into place), the lock, and the service manager's reload; `temporary_name`, `is_temporary`.
- `archive`: the paths an archive version of an earlier release recorded under `paths` of `placed.json`, and their removal
  (`take_away_archive_paths`, `restore_archive_links`, `forget_archive_paths`, `archive_enabled_units`,
  `remove_dangling_unit_links`).
- `unit_control`: the write side of the service manager (`UnitControl`, `UnitControlError`), `Systemctl` over a
  `CommandLauncher` (`LaunchError`).
- `error`: `PlacedError`, with its class and reason as a step or force record reports them, and `Owner`.
- `fakes`, `rig`: for tests. `FaultFs` (the real filesystem that records each write and fails the n-th one), `FakeUnitControl`,
  `FakeLauncher`, `Log` and its events; and `World`, the scratch host of the Rust tests, with the helpers they share.
- `_sys`, `_json` (private): the file layer over komira's `libc`, the one owner of the package's external calls (`IoError` is
  the Rust `io::Error`), and serde_json's pretty layout, sorted objects and the field readers of a serde derive over komira's
  `json`.

Not ported: the macOS side. `PlacedRecord`'s `created_dirs` and the `macos-pkg` installer's use of this crate are ported with
`hostkeeper_install`; the launchd world of the Rust tests' support (`World::launchd`) is `Roots.new()` with the unit directory
given.

Where the port differs from the Rust, a module's header says so. The decisions that recur:

- A closure becomes a trait or data, and a port is a type parameter, not a boxed trait object: `Placer[F, U]` over an `Fs` and
  a `UnitControl`, `Systemctl[L]` over a `CommandLauncher`, `Store[F]` over an `Fs`. Filesystems, unit controls, launchers and
  every fake are handles: their copies share what they hold, as the Rust `Arc` does, through std's `ArcPointer`.
- What Rust adds to a type in another module is a free function: `archive_paths` and the methods `Placer` has in `archive.rs`
  take the record or the placer; `PlacedRecord`'s maps (`BTreeMap`) are private, sorted lists behind `put_installed`,
  `put_tombstone`, `installed_entry`, `tombstone`, `installed_services` and `tombstone_services`.
- An enum with data is a struct with a `kind` (`comptime` constants) and the fields of every kind, a static constructor per
  variant and `write_to` writing the Rust `Display`; an error enum is one struct the same way. `PlacedError`'s field for the
  `Units` variant is `units_error` (`units` is the variant's constructor).
- What a serde derive does is written out: the fields in the order of the struct, `skip_serializing_if` as a test of each, and
  `#[serde(flatten)]` of the keys of another writer as keys in the byte order of their names (serde_json's `Map` is a
  `BTreeMap`), every object inside them sorted too. A number is kept as written, so `1.50` stays `1.50` where serde_json
  writes `1.5`; a message about a record of the wrong shape names no line and column.
- The lock is a value that lives to its last use, as every Mojo value does: a function that holds it across a call ends with
  `_ = lock^`, and the lock is released by being dropped (it unlocks before it closes, so a copy of its descriptor that a
  child process holds until its exec does not keep it held).
- `IoError` is the Rust `io::Error`: `<strerror text> (os error <n>)`.

Every error writes the Rust text word for word, but where only a library's own message differs (an operating-system error,
komira `json`'s parse message). The public functions take and return owned values only; no raw pointers. The package owns its
external calls (`fsync`, `dup`, `umask`, `mkfifo`) in one module, `_sys`; everything else is komira's `libc`.

## Examples

A record is saved under the lock and loaded again, and the file is serde_json's pretty layout of it, with the key of a newer
writer kept and written after the known ones (the rig's `World` is a scratch host under the test directory):

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from runtime_paths import test_tmpdir
from hostkeeper_placed.rig import World, put
from hostkeeper_placed.store import InstalledEntry, PlacedRecord

var world = World.new(test_tmpdir(), "readme_record")
put(world.host("/var/lib/hostkeeper/placed.json"), '{"schema":1,"future":{"b":1,"a":[2]},"installed":{"web":{"installer":"apt"}}}')
var record = world.placer().store().load()
var entry = record.installed_entry("web").value().copy()
entry.version = Optional[String]("1.4.0-1")
entry.add_link("/etc/systemd/system/multi-user.target.wants/web.service")
record.put_installed("web", entry^)
var lock = world.placer().lock()
world.placer().store().save(record, lock)
_ = lock^
assert_equal(
    world.placed_text().value(),
    '{\n  "schema": 1,\n  "uninstalling": {},\n  "installed": {\n    "web": {\n      "installer": "apt",\n      "version": "1.4.0-1",\n'
    + '      "links": [\n        "/etc/systemd/system/multi-user.target.wants/web.service"\n      ]\n    }\n  },\n'
    + '  "future": {\n    "a": [\n      2\n    ],\n    "b": 1\n  }\n}\n',
)
assert_equal(world.placer().store().load().extra_json("future").value(), '{"a":[2],"b":1}')
```

The switch sets `previous` to the version `current` named and `current` to the new one, each a link renamed into place; a
switch to the version `current` already names writes nothing:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from hostkeeper_config.names import ServiceName, Version
from runtime_paths import test_tmpdir
from hostkeeper_placed._sys import mkdir_p
from hostkeeper_placed.rig import World

var world = World.new(test_tmpdir(), "readme_switch")
mkdir_p(world.host("/var/lib/hostkeeper/packages/web/1.0.0"))
mkdir_p(world.host("/var/lib/hostkeeper/packages/web/1.1.0"))
var placer = world.placer()
assert_true(placer.switch_current(ServiceName.parse("web"), Version.parse("1.0.0")))
assert_true(placer.switch_current(ServiceName.parse("web"), Version.parse("1.1.0")))
assert_equal(placer.current("web").value(), "1.1.0")
assert_equal(placer.previous("web").value(), "1.0.0")
assert_false(placer.switch_current(ServiceName.parse("web"), Version.parse("1.1.0")))
```

A `current` that is anything but a link to a version beside it is a path conflict: it is the release's fault (class
`Release`), nothing is overwritten, and the text names what holds the path:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from hostkeeper_config.manifest import Class
from hostkeeper_placed.error import Owner, PlacedError

var error = PlacedError.path_conflict("/var/lib/hostkeeper/packages/web/current", Owner.link("../other/1.0.0"))
assert_equal(String(error), "/var/lib/hostkeeper/packages/web/current is held by a link to ../other/1.0.0")
assert_true(error.class_() == Class.RELEASE)
assert_equal(error.reason(), "path_conflict")
```

`systemctl stop` exits 5 for a unit systemd has not loaded; that is no error for a stop, and every other end is:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from hostkeeper_placed.fakes import FakeLauncher
from hostkeeper_placed.unit_control import LaunchError, Systemctl

var absent = Systemctl(FakeLauncher.failing_with(LaunchError.exit(5)))
absent.stop_unit("web.service")
var refused = String()
try:
    absent.start_unit("web.service")
except e:
    refused = String(e)
assert_equal(refused, "systemctl start -- web.service failed: exit status 5")
```
