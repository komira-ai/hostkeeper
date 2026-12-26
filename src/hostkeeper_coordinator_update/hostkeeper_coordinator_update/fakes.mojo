# =============================================================================
# fakes.mojo -- the fakes and the world of the update's tests: docker held in
# memory, the coordinator's version route, the pause, the published releases,
# the verifier, and one machine with the old coordinator running.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/tests_fake.rs (`Container`,
# `NewBehaviour`, `FakeEngine`, `FakeProbe`, `FakePause`, `FakeSource`), of
# `FakeVerifier`, `good_attestation` and `nth_commit` of
# crates/xtask/src/release/fakes.rs, of `fake_image` of release/image_index.rs
# and of the shared world of tests.rs (`world`, `old_container`, `old_image`,
# `publish`, `flags`, `update`, `refused`, `loaded`, `marker`). Every call a
# fake gets is recorded as the Rust records it.
#
# Deviations from the Rust: a fake that needs interior mutability in Rust is a
# struct whose methods take `mut self` here, so a test owns its fakes and the
# update borrows them; the Rust `FakeVerifier::with(closure)` is the five
# constructors of the answers the tests give (`good`, `attesting`,
# `signed_by`, `naming`, `silent`, `failing`); a fake that panics in Rust
# raises an error here; `world` takes the scratch directory of the test run
# (`test_tmpdir()` is a test dependency, so this package cannot call it).
# =============================================================================

from std.testing import assert_equal

from crypto import hex_lower_array_32, sha256
from hostkeeper_config import Platform
from json import JsonValue, parse_json_bytes, parse_json_value
from tar import TarHeader, TarKind, TarReader, write_end, write_entry

from hostkeeper_coordinator_update.contract import (
    Commit,
    REPO,
    SIGNER_REF,
    SIGNER_WORKFLOW,
    SUMS,
    Signer,
    Version,
    bundle_of,
    image_name,
)
from hostkeeper_coordinator_update.files import (
    discard_tree,
    file_sha256,
    join,
    list_names,
    make_dirs,
    path_exists,
    read_text,
    write_new,
)
from hostkeeper_coordinator_update.ports import (
    Attestation,
    Engine,
    FetchError,
    Pause,
    PortError,
    Probe,
    Probed,
    Release,
    Releases,
    StoredAsset,
    Verifier,
)
from hostkeeper_coordinator_update.public import API, CA_BUNDLE, SITE
from hostkeeper_coordinator_update.update import (
    GH,
    TRUSTED_ROOT,
    Flags,
    UpdateError,
    update,
)

comptime OLD_ID = "oldid0000000000"
"""The id of the container the tests start with."""
comptime NEW_ID = "newid0000000000"
"""The id of the container the program creates."""
comptime NAME = "hostkeeper-coordinator"
"""The coordinator's container."""
comptime NEXT = "hostkeeper-coordinator-next"
"""The name of the container the program creates."""


def utf8(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def v(text: String) raises -> Version:
    """The version `text`."""
    try:
        return Version.parse(text)
    except e:
        raise Error("not a version: " + String(e))


def sha(bytes: List[UInt8]) -> String:
    """The SHA-256 of `bytes`, 64 lowercase hex digits."""
    return hex_lower_array_32(sha256(Span(bytes)))


def digest_of(bytes: List[UInt8]) -> String:
    """`sha256:<hex>` of `bytes`."""
    return "sha256:" + sha(bytes)


def name_of(path: String) -> String:
    """The last component of `path`."""
    var cut = path.rfind("/")
    if cut < 0:
        return path.copy()
    return String(path[byte = cut + 1 :])


def nth_commit(n: UInt64) -> Commit:
    """The commit numbered `n` of a fake history: `n` in hex, 40 digits."""
    var text = String()
    for i in range(40):
        var shift = (39 - i) * 4
        var nibble = 0
        if shift < 64:
            nibble = Int((n >> UInt64(shift)) & 15)
        if nibble < 10:
            text += chr(48 + nibble)
        else:
            text += chr(97 + nibble - 10)
    return Commit(unchecked=text)


def scratch(base: String, name: String) raises -> String:
    """An empty directory `<base>/<name>` of its own for one test."""
    var path = join(base, name)
    discard_tree(path)
    make_dirs(path, "make " + path)
    return path^


def dir_names(dir: String) raises -> List[String]:
    """The names in `dir`, sorted."""
    var names = list_names(dir, "read " + dir)
    for i in range(1, len(names)):
        var j = i
        while j > 0 and names[j] < names[j - 1]:
            var t = names[j].copy()
            names[j] = names[j - 1].copy()
            names[j - 1] = t^
            j -= 1
    return names^


def joined(items: List[String]) -> String:
    """`items` one per line, for a message."""
    var out = String()
    for i in range(len(items)):
        out += "\n  " + String(i) + ": " + items[i]
    return out^


def assert_strings(got: List[String], want: List[String]) raises:
    """Fails unless `got` and `want` hold the same texts in the same order."""
    assert_equal(joined(got), joined(want))


def member_set(obj: JsonValue, key: String, value: JsonValue) -> JsonValue:
    """`obj` with the member `key` set to `value` (replaced, or added last)."""
    var out = JsonValue.empty_object()
    try:
        var seen = False
        for i in range(obj.num_members()):
            var k = obj.key_at(i)
            if k == key:
                out.set_member(k^, value.copy())
                seen = True
            else:
                out.set_member(k^, obj.value_at(i))
        if not seen:
            out.set_member(key.copy(), value.copy())
    except:
        # `obj` is an object and every index is in range: this cannot happen.
        pass
    return out^


def _has(items: List[String], text: String) -> Bool:
    for i in range(len(items)):
        if items[i] == text:
            return True
    return False


@fieldwise_init
struct FakeContainer(Copyable, Movable):
    """One container of the fake: its inspect JSON and what it is doing."""

    var id: String
    """Its id."""
    var name: String
    """Its name."""
    var inspect: JsonValue
    """The inspect JSON it starts from (the fake sets `Id`, `Name`, `State`
    and `RestartCount`)."""
    var running: Bool
    """Whether it runs."""
    var restarting: Bool
    """Whether it is restarting."""
    var restart_count: Int
    """How many times it restarted."""
    var logs: String
    """What its log says."""


@fieldwise_init
struct NewBehaviour(Copyable, Movable):
    """What the new container does once started."""

    var exits: Bool
    """It stops again at once."""
    var restarting: Bool
    """It is restarting."""
    var restart_count: Int
    """It has restarted this many times."""

    @staticmethod
    def calm() -> NewBehaviour:
        """A container that runs, and never restarted."""
        return NewBehaviour(False, False, 0)


struct FakeEngine(Engine, Movable):
    """Docker, in memory. Every call is recorded as `<operation>
    <argument>...`; a call listed in `fail` (by that text) fails."""

    var containers: List[FakeContainer]
    """The containers."""
    var image_keys: List[String]
    """The tags and ids of the images."""
    var image_values: List[JsonValue]
    """The inspect JSON of each image, in the order of `image_keys`."""
    var log: List[String]
    """The calls, in order."""
    var fail: List[String]
    """The calls that fail."""
    var loads: Bool
    """Whether a load puts an image in the images."""
    var loads_tag: String
    """The tag a load gives its image."""
    var loads_id: String
    """The id a load gives its image."""
    var created_names: List[String]
    """The names of the creates."""
    var created_bodies: List[JsonValue]
    """The bodies of the creates."""
    var new_behaviour: NewBehaviour
    """What the new container does once started."""
    var stay_down: List[String]
    """Containers that start and are not running afterwards."""
    var vanish: List[String]
    """Containers whose inspect answers a 404 (one that vanished)."""

    def __init__(out self):
        self.containers = List[FakeContainer]()
        self.image_keys = List[String]()
        self.image_values = List[JsonValue]()
        self.log = List[String]()
        self.fail = List[String]()
        self.loads = False
        self.loads_tag = String()
        self.loads_id = String()
        self.created_names = List[String]()
        self.created_bodies = List[JsonValue]()
        self.new_behaviour = NewBehaviour.calm()
        self.stay_down = List[String]()
        self.vanish = List[String]()

    def failing(mut self, call: String):
        """Makes the call `call` fail."""
        self.fail.append(call.copy())

    def calls(self) -> List[String]:
        """The calls so far."""
        return self.log.copy()

    def add_container(mut self, var container: FakeContainer):
        """Adds a container."""
        self.containers.append(container^)

    def add_image(mut self, key: String, image: JsonValue):
        """Sets the image `key` (a tag or an id) to `image`."""
        for i in range(len(self.image_keys)):
            if self.image_keys[i] == key:
                self.image_values[i] = image.copy()
                return
        self.image_keys.append(key.copy())
        self.image_values.append(image.copy())

    def clear_images(mut self):
        """Removes every image."""
        self.image_keys = List[String]()
        self.image_values = List[JsonValue]()

    def loads_as(mut self, tag: String, id: String):
        """A load puts the image `tag` with the id `id` in the images."""
        self.loads = True
        self.loads_tag = tag.copy()
        self.loads_id = id.copy()

    def loads_nothing(mut self):
        """A load puts no image in the images."""
        self.loads = False

    def _find(self, key: String) -> Int:
        for i in range(len(self.containers)):
            if self.containers[i].id == key or self.containers[i].name == key:
                return i
        return -1

    def is_running(self, key: String) -> Bool:
        """Whether the container `key` runs."""
        var at = self._find(key)
        return at >= 0 and self.containers[at].running

    def exists(self, key: String) -> Bool:
        """Whether the container `key` is there."""
        return self._find(key) >= 0

    def _record(mut self, call: String) raises PortError:
        var fails = _has(self.fail, call)
        self.log.append(call.copy())
        if fails:
            raise PortError("docker " + call, "HTTP 500: it failed")

    def container(mut self, name_or_id: String) raises PortError -> Optional[JsonValue]:
        self._record("inspect " + name_or_id)
        if _has(self.vanish, name_or_id):
            return Optional[JsonValue]()
        var at = self._find(name_or_id)
        if at < 0:
            return Optional[JsonValue]()
        var c = self.containers[at].copy()
        var state = JsonValue.empty_object()
        try:
            state.set_member(String("Running"), JsonValue.from_bool(c.running))
            state.set_member(String("Restarting"), JsonValue.from_bool(c.restarting))
        except:
            pass
        var inspect = member_set(c.inspect, "Id", JsonValue.from_string(c.id.copy()))
        inspect = member_set(inspect, "Name", JsonValue.from_string("/" + c.name))
        inspect = member_set(inspect, "State", state)
        inspect = member_set(inspect, "RestartCount", JsonValue.from_i64(Int64(c.restart_count)))
        return Optional[JsonValue](inspect^)

    def image(mut self, reference: String) raises PortError -> Optional[JsonValue]:
        self._record("image " + reference)
        for i in range(len(self.image_keys)):
            if self.image_keys[i] == reference:
                return Optional[JsonValue](self.image_values[i].copy())
        return Optional[JsonValue]()

    def load(mut self, tar: String) raises PortError:
        self._record("load " + name_of(tar))
        if self.loads:
            var tag = self.loads_tag.copy()
            var loaded = member_set(JsonValue.empty_object(), "Id", JsonValue.from_string(self.loads_id.copy()))
            self.add_image(tag, loaded)

    def create(mut self, name: String, body: JsonValue) raises PortError -> String:
        self._record("create " + name)
        self.created_names.append(name.copy())
        self.created_bodies.append(body.copy())
        self.containers.append(
            FakeContainer(
                String(NEW_ID),
                name.copy(),
                JsonValue.empty_object(),
                False,
                False,
                0,
                String("the new coordinator's last words"),
            )
        )
        return String(NEW_ID)

    def stop(mut self, id: String, timeout_secs: UInt64) raises PortError:
        self._record("stop " + id + " " + String(timeout_secs))
        var at = self._find(id)
        if at >= 0:
            self.containers[at].running = False

    def start(mut self, id: String) raises PortError:
        self._record("start " + id)
        var down = _has(self.stay_down, id)
        var at = self._find(id)
        if at >= 0:
            self.containers[at].running = not down
            if self.containers[at].id == NEW_ID:
                self.containers[at].running = not self.new_behaviour.exits
                self.containers[at].restarting = self.new_behaviour.restarting
                self.containers[at].restart_count = self.new_behaviour.restart_count

    def remove(mut self, id: String) raises PortError:
        self._record("remove " + id)
        var kept = List[FakeContainer]()
        for i in range(len(self.containers)):
            if self.containers[i].id != id:
                kept.append(self.containers[i].copy())
        self.containers = kept^

    def rename(mut self, id: String, name: String) raises PortError:
        self._record("rename " + id + " " + name)
        var at = self._find(id)
        if at >= 0:
            self.containers[at].name = name.copy()

    def logs(mut self, id: String, tail: UInt32) raises PortError -> String:
        self._record("logs " + id + " " + String(tail))
        var at = self._find(id)
        if at >= 0:
            return self.containers[at].logs.copy()
        return String()


struct FakeProbe(Movable, Probe):
    """The coordinator's version route: the answer to a plain query, and the
    answers to the `at_least` queries in order (the last repeats)."""

    var plain: Probed
    """The answer to a query with no `at_least`."""
    var at_least: List[Probed]
    """The answers to the queries with one; the last is repeated."""
    var calls: List[Optional[Version]]
    """Each query's `at_least`."""

    def __init__(out self, var plain: Probed, var at_least: List[Probed]):
        self.plain = plain^
        self.at_least = at_least^
        self.calls = List[Optional[Version]]()

    def version(mut self, at_least: Optional[Version]) -> Probed:
        self.calls.append(at_least.copy())
        if not at_least:
            return self.plain.copy()
        if len(self.at_least) > 1:
            return self.at_least.pop(0)
        if len(self.at_least) == 1:
            return self.at_least[0].copy()
        return Probed.failed("not scripted")

    def calls_text(self) -> List[String]:
        """Each query's `at_least` as `none` or `X.Y.Z`."""
        var out = List[String]()
        for i in range(len(self.calls)):
            if self.calls[i]:
                out.append(String(self.calls[i].value()))
            else:
                out.append(String("none"))
        return out^


def answers(var first: Probed) -> List[Probed]:
    """The `at_least` answers `first`."""
    var out = List[Probed]()
    out.append(first^)
    return out^


def answers2(var first: Probed, var second: Probed) -> List[Probed]:
    """The `at_least` answers `first`, then `second`."""
    var out = List[Probed]()
    out.append(first^)
    out.append(second^)
    return out^


struct FakePause(Movable, Pause):
    """A pause that records the seconds it was asked to wait."""

    var waits: List[UInt64]
    """The seconds of each pause."""

    def __init__(out self):
        self.waits = List[UInt64]()

    def pause(mut self, secs: UInt64):
        self.waits.append(secs)

    def waits_text(self) -> List[String]:
        """The seconds of each pause, as text."""
        var out = List[String]()
        for i in range(len(self.waits)):
            out.append(String(self.waits[i]))
        return out^


@fieldwise_init
struct FakeAsset(Copyable, Movable):
    """An asset to publish: its name and its bytes."""

    var name: String
    """The file name."""
    var data: List[UInt8]
    """The bytes."""


struct FakeSource(Movable, Releases):
    """The published releases of each repository and the bytes of their
    assets, in memory. A download writes the bytes to the directory it is
    given; it fails, writing nothing, once `downloads_left` downloads have
    succeeded (a transfer cut short, or GitHub's limit used up when `limited`
    is set), and for a release, asset or repository the source does not hold.
    The list answers that the limit is used up when `list_limited` is set.
    Each download is recorded as `<repo> <tag> <name>`."""

    var repos: List[String]
    """The repositories that have releases."""
    var lists: List[List[Release]]
    """The releases of each repository, in the order of `repos`."""
    var byte_keys: List[String]
    """`<repo>\\n<tag>\\n<name>` of each asset."""
    var byte_values: List[List[UInt8]]
    """The bytes of each asset, in the order of `byte_keys`."""
    var downloads_left: Optional[Int]
    """When set, downloads fail once this many have succeeded."""
    var limited: Bool
    """The downloads `downloads_left` stops fail as GitHub's limit, not as a
    cut transfer."""
    var list_limited: Bool
    """The list answers that GitHub's limit is used up."""
    var downloads: List[String]
    """The downloads made, `<repo> <tag> <name>` each."""

    def __init__(out self):
        self.repos = List[String]()
        self.lists = List[List[Release]]()
        self.byte_keys = List[String]()
        self.byte_values = List[List[UInt8]]()
        self.downloads_left = Optional[Int]()
        self.limited = False
        self.list_limited = False
        self.downloads = List[String]()

    def publish(mut self, repo: String, tag: String, commit: String, var assets: List[FakeAsset]):
        """Publishes the release `tag` of `repo` at `commit` with `assets`."""
        self.add(repo, tag, commit, False, assets^)

    def add(mut self, repo: String, tag: String, commit: String, draft: Bool, var assets: List[FakeAsset]):
        """Adds a release, a draft when `draft` is set."""
        var stored = List[StoredAsset]()
        for i in range(len(assets)):
            stored.append(StoredAsset(assets[i].name.copy(), Optional[String]()))
            self.byte_keys.append(repo + "\n" + tag + "\n" + assets[i].name)
            self.byte_values.append(assets[i].data.copy())
        var release = Release(tag.copy(), commit.copy(), draft, stored^)
        for i in range(len(self.repos)):
            if self.repos[i] == repo:
                self.lists[i].append(release^)
                return
        self.repos.append(repo.copy())
        var first = List[Release]()
        first.append(release^)
        self.lists.append(first^)

    def list(mut self, repo: String) raises FetchError -> List[Release]:
        if self.list_limited:
            raise FetchError.rate_limited("the list: HTTP 403")
        for i in range(len(self.repos)):
            if self.repos[i] == repo:
                return self.lists[i].copy()
        raise FetchError.failed(PortError("list the releases of " + repo, "HTTP 404"))

    def download(mut self, repo: String, tag: String, name: String, dir: String) raises FetchError:
        var what = "download " + name + " of " + repo + " " + tag
        if self.downloads_left:
            var left = self.downloads_left.value()
            if left == 0 and self.limited:
                raise FetchError.rate_limited(what + ": HTTP 429")
            if left == 0:
                raise FetchError.failed(PortError(what, "the connection was reset"))
            self.downloads_left = Optional[Int](left - 1)
        var key = repo + "\n" + tag + "\n" + name
        var at = -1
        for i in range(len(self.byte_keys)):
            if self.byte_keys[i] == key:
                at = i
        if at < 0:
            raise FetchError.failed(PortError(what, "no such asset"))
        var path = join(dir, name)
        if path_exists(path):
            # The Rust fake asserts this: a download never overwrites.
            raise FetchError.failed(PortError(what, "a download never overwrites: " + path))
        try:
            write_new(path, Span(self.byte_values[at]), "write " + path)
        except e:
            raise FetchError.failed(PortError(what, String(e)))
        self.downloads.append(repo + " " + tag + " " + name)


def good_attestation(file: String, commit: String) raises -> Attestation:
    """The attestation the signer of this repository makes of the file at
    `file` built from `commit`."""
    var subjects = List[String]()
    subjects.append(file_sha256(file))
    return Attestation(String(SIGNER_WORKFLOW), String(SIGNER_REF), commit.copy(), subjects^)


struct FakeVerifier(Movable, Verifier):
    """A verifier that answers by its mode, and records each call as
    `online <name>` or `offline <name> <bundle name>`, and the signer's
    workflow it was asked for in `signers`."""

    comptime ATTESTS: Int = 0
    """Every file is attested, by `workflow` (or the signer's) for `commit`,
    naming `subject` (or the file's SHA-256)."""
    comptime SILENT: Int = 1
    """No attestation verifies."""
    comptime FAILS: Int = 2
    """The verifier fails with `error` (and wants a bundle)."""

    var mode: Int
    """One of the three above."""
    var commit: String
    """The commit an attestation names."""
    var workflow: Optional[String]
    """The signer workflow an attestation names, instead of the signer's."""
    var subject: Optional[String]
    """The digest an attestation names, instead of the file's SHA-256."""
    var error: PortError
    """The error of `FAILS`."""
    var calls: List[String]
    """The calls, `online <name>` or `offline <name> <bundle name>`."""
    var signers: List[String]
    """The signer workflow of each call."""

    def __init__(
        out self,
        mode: Int,
        commit: String,
        workflow: Optional[String],
        subject: Optional[String],
        error: PortError,
    ):
        self.mode = mode
        self.commit = commit.copy()
        self.workflow = workflow.copy()
        self.subject = subject.copy()
        self.error = error.copy()
        self.calls = List[String]()
        self.signers = List[String]()

    @staticmethod
    def attesting(commit: String) -> FakeVerifier:
        """Every file is attested by this repository's signer for `commit`."""
        return FakeVerifier(FakeVerifier.ATTESTS, commit, Optional[String](), Optional[String](), PortError("", ""))

    @staticmethod
    def good(commit: Commit) -> FakeVerifier:
        """A verifier for which every file is attested by this repository's
        signer for `commit`."""
        return FakeVerifier.attesting(commit.as_str())

    @staticmethod
    def signed_by(commit: String, workflow: String) -> FakeVerifier:
        """Every file is attested for `commit` by the signer workflow
        `workflow`."""
        return FakeVerifier(
            FakeVerifier.ATTESTS, commit, Optional[String](workflow.copy()), Optional[String](), PortError("", "")
        )

    @staticmethod
    def naming(commit: String, subject: String) -> FakeVerifier:
        """Every file is attested for `commit`, naming the digest `subject`
        and not the file's."""
        return FakeVerifier(
            FakeVerifier.ATTESTS, commit, Optional[String](), Optional[String](subject.copy()), PortError("", "")
        )

    @staticmethod
    def silent() -> FakeVerifier:
        """No attestation verifies."""
        return FakeVerifier(FakeVerifier.SILENT, "", Optional[String](), Optional[String](), PortError("", ""))

    @staticmethod
    def failing(why: PortError) -> FakeVerifier:
        """The verifier fails with `why`; a call with no bundle (an online
        check) is an error of its own, as the Rust test's panic."""
        return FakeVerifier(FakeVerifier.FAILS, "", Optional[String](), Optional[String](), why)

    def verify(
        mut self, signer: Signer, file: String, bundle: Optional[String], commit: Commit
    ) raises PortError -> List[Attestation]:
        if bundle:
            self.calls.append("offline " + name_of(file) + " " + name_of(bundle.value()))
        else:
            self.calls.append("online " + name_of(file))
        self.signers.append(signer.workflow.copy())
        if self.mode == FakeVerifier.SILENT:
            return List[Attestation]()
        if self.mode == FakeVerifier.FAILS:
            if not bundle:
                raise PortError("verify", "the check is offline only")
            raise self.error.copy()
        var attestation = Attestation(String(), String(), String(), List[String]())
        var wanted_commit = self.commit.copy()
        try:
            attestation = good_attestation(file, wanted_commit)
        except e:
            raise PortError("hash the attested file", String(e))
        if self.workflow:
            attestation.signer_workflow = self.workflow.value().copy()
        if self.subject:
            var subjects = List[String]()
            subjects.append(self.subject.value().copy())
            attestation.subjects = subjects^
        var out = List[Attestation]()
        out.append(attestation^)
        return out^


comptime OCI_LAYOUT = '{"imageLayoutVersion":"1.0.0"}'
"""The `oci-layout` of an image."""
comptime INDEX_MEDIA_TYPE = "application/vnd.oci.image.index.v1+json"
"""The media type of an image index."""
comptime MANIFEST_MEDIA_TYPE = "application/vnd.docker.distribution.manifest.v2+json"
"""The media type of the manifest of the fake image."""


def _quote(text: String) -> String:
    return JsonValue.from_string(text.copy()).serialize()


def fake_image(arch: String, marker: String) raises -> List[UInt8]:
    """An image tarball as buildx writes one, for the tests of the steps that
    read a whole release: one manifest of `arch`, whose config and one layer
    hold `marker`. The JSON is written with its keys in sorted order, as
    serde_json writes the Rust's."""
    var config = utf8('{"architecture":' + _quote(arch) + ',"marker":' + _quote(marker) + "}")
    var layer = utf8("layer " + marker)
    var manifest = utf8(
        '{"config":{"digest":"'
        + digest_of(config)
        + '","size":'
        + String(len(config))
        + '},"layers":[{"digest":"'
        + digest_of(layer)
        + '","size":'
        + String(len(layer))
        + '}],"mediaType":"'
        + String(MANIFEST_MEDIA_TYPE)
        + '","schemaVersion":2}'
    )
    var index = utf8(
        '{"manifests":[{"digest":"'
        + digest_of(manifest)
        + '","mediaType":"'
        + String(MANIFEST_MEDIA_TYPE)
        + '","platform":{"architecture":'
        + _quote(arch)
        + ',"os":"linux"},"size":'
        + String(len(manifest))
        + '}],"mediaType":"'
        + String(INDEX_MEDIA_TYPE)
        + '","schemaVersion":2}'
    )
    var out = List[UInt8]()
    var layout = utf8(String(OCI_LAYOUT))
    write_entry(out, TarHeader("oci-layout", TarKind.REGULAR, 0o644), Span(layout))
    write_entry(out, TarHeader("index.json", TarKind.REGULAR, 0o644), Span(index))
    write_entry(out, TarHeader("blobs/sha256/" + sha(config), TarKind.REGULAR, 0o644), Span(config))
    write_entry(out, TarHeader("blobs/sha256/" + sha(layer), TarKind.REGULAR, 0o644), Span(layer))
    write_entry(out, TarHeader("blobs/sha256/" + sha(manifest), TarKind.REGULAR, 0o644), Span(manifest))
    write_end(out)
    return out^


def commit_text() -> String:
    """The commit of the published releases: `nth_commit(7)`."""
    return nth_commit(7).as_str()


def image_tar() raises -> List[UInt8]:
    """The image tarball of the tests."""
    return fake_image("amd64", "m")


def config_id() raises -> String:
    """The id a classic image store gives the fake image: its config digest."""
    return digest_of(utf8('{"architecture":"amd64","marker":"m"}'))


def manifest_id() raises -> String:
    """The manifest digest the fake image's `index.json` names, read with
    komira's tar reader."""
    var reader = TarReader(image_tar())
    while True:
        var next = reader.next()
        if not next:
            break
        var entry = next.value().copy()
        if entry.path_text() == "index.json":
            var data = List[UInt8]()
            data.extend(reader.data(entry))
            var index = parse_json_bytes(data)
            return index.get("manifests").element_at(0).get("digest").as_string()
    raise Error("no index.json")


def publish(mut source: FakeSource, tag: String, draft: Bool, var tar: List[UInt8]) raises:
    """Publishes the release `tag` with the image tarball `tar` and the sums
    that list it."""
    var version = Version.of_tag(tag)
    var parsed = Version(0, 0, 0)
    if version:
        parsed = version.value()
    var name = image_name(parsed, Platform.LINUX_X86_64)
    var sums = sha(tar) + "  " + name + "\n" + sha(utf8("other")) + "  other\n"
    var assets = List[FakeAsset]()
    assets.append(FakeAsset(name.copy(), tar^))
    assets.append(FakeAsset(bundle_of(name), utf8("{}")))
    assets.append(FakeAsset(String(SUMS), utf8(sums)))
    source.add(String(REPO), tag, commit_text(), draft, assets^)


def old_container() raises -> JsonValue:
    """The inspect of the running coordinator container of the tests."""
    return parse_json_value(
        String('{"Id":"')
        + OLD_ID
        + '","Image":"sha256:oldimage","Config":{"Hostname":"abc123","Domainname":"","User":"65532",'
        + '"Image":"hostkeeper-coordinator:0.1.218","Entrypoint":["/hostkeeper-coordinator"],'
        + '"Cmd":["serve","--listen","192.0.2.5:8444","--database-dsn-file","/run/secrets/db-dsn"],'
        + '"WorkingDir":"/","Env":["PATH=/usr/local/bin","TZ=UTC","SSL_CERT_FILE=/etc/ssl/ca.pem"],'
        + '"Labels":{"org.opencontainers.image.version":"0.1.218","com.docker.compose.service":"coordinator"}},'
        + '"HostConfig":{"Binds":["/srv/hostkeeper-coordinator/etc:/etc/hostkeeper-coordinator:ro",'
        + '"hostkeeper-coordinator_hostkeeper-coordinator:/var/lib/hostkeeper-coordinator"],'
        + '"RestartPolicy":{"Name":"unless-stopped","MaximumRetryCount":0},"NetworkMode":"host"},'
        + '"Mounts":[{"Type":"bind","Source":"/srv/hostkeeper-coordinator/etc",'
        + '"Destination":"/etc/hostkeeper-coordinator","RW":false},'
        + '{"Type":"volume","Name":"hostkeeper-coordinator_hostkeeper-coordinator",'
        + '"Destination":"/var/lib/hostkeeper-coordinator","RW":true}],'
        + '"NetworkSettings":{"Networks":{"host":{}}}}'
    )


def old_image() raises -> JsonValue:
    """The image the old container runs."""
    return parse_json_value(
        String('{"Id":"sha256:oldimage","RepoTags":["hostkeeper-coordinator:0.1.218"],"Config":{"User":"65532",')
        + '"Entrypoint":["/hostkeeper-coordinator"],"Cmd":["serve"],"WorkingDir":"/",'
        + '"Env":["PATH=/usr/local/bin","SSL_CERT_FILE=/etc/ssl/ca.pem"],'
        + '"Labels":{"org.opencontainers.image.version":"0.1.218"}}}'
    )


struct World(Movable):
    """Everything one update runs against: a machine with the old coordinator
    running, and a published release 0.1.219 (and older, draft and foreign
    ones)."""

    var download: String
    """The download directory."""
    var source: FakeSource
    """The published releases."""
    var verifier: FakeVerifier
    """The verifier."""
    var engine: FakeEngine
    """Docker."""
    var probe: FakeProbe
    """The coordinator's version route."""
    var pause: FakePause
    """The pause."""

    def __init__(
        out self,
        var download: String,
        var source: FakeSource,
        var verifier: FakeVerifier,
        var engine: FakeEngine,
        var probe: FakeProbe,
        var pause: FakePause,
    ):
        self.download = download^
        self.source = source^
        self.verifier = verifier^
        self.engine = engine^
        self.probe = probe^
        self.pause = pause^

    def flags(self) -> Flags:
        """The flags of a run on this machine."""
        return Flags(
            String(NAME),
            self.download,
            "/run/docker.sock",
            "https://coordinator.example.com:8444",
            "/etc/ca.pem",
            Platform.LINUX_X86_64,
            Optional[Version](),
            3,
            5,
            30,
            "curl",
            String(GH),
            String(TRUSTED_ROOT),
            String(CA_BUNDLE),
            String(API),
            String(SITE),
        )

    def update_with(mut self, flags: Flags) raises UpdateError -> List[String]:
        """One update with `flags`."""
        return update(self.source, self.verifier, self.engine, self.probe, self.pause, flags)

    def update(mut self) raises UpdateError -> List[String]:
        """One update with this machine's flags."""
        var flags = self.flags()
        return self.update_with(flags)

    def refused(mut self) raises -> String:
        """The text of the error one update ends with; fails when it does
        not."""
        try:
            _ = self.update()
        except e:
            return String(e)
        raise Error("the update was not refused")

    def refused_with(mut self, flags: Flags) raises -> String:
        """The text of the error one update with `flags` ends with; fails when
        it does not."""
        try:
            _ = self.update_with(flags)
        except e:
            return String(e)
        raise Error("the update was not refused")

    def loaded(self) -> Bool:
        """Whether docker was asked to load an image."""
        var calls = self.engine.calls()
        for i in range(len(calls)):
            if calls[i].startswith("load "):
                return True
        return False

    def marker(self) -> Optional[String]:
        """The text of the marker of the failed version 0.1.219, when it is
        there."""
        try:
            return Optional[String](read_text(join(self.download, "failed-v0.1.219")))
        except:
            return Optional[String]()


def update_text[S: Releases](mut source: S, mut w: World, flags: Flags) raises -> String:
    """The text of the error one update ends with, over `source` in place of
    the machine's own and the other fakes of `w`; fails when it does not."""
    try:
        _ = update(source, w.verifier, w.engine, w.probe, w.pause, flags)
    except e:
        return String(e)
    raise Error("the update was not refused")


def world(base: String, name: String) raises -> World:
    """A machine for the test `name`, in a directory of its own under `base`."""
    var root = scratch(base, name)
    var download = join(root, "downloads")
    make_dirs(download, "make " + download)
    var source = FakeSource()
    publish(source, "v0.1.218", False, image_tar())
    publish(source, "v0.1.219", False, image_tar())
    publish(source, "v0.1.220", True, image_tar())
    source.publish(String(REPO), "nightly", commit_text(), List[FakeAsset]())
    var engine = FakeEngine()
    engine.add_container(
        FakeContainer(
            String(OLD_ID), String(NAME), old_container(), True, False, 0, String("the old coordinator")
        )
    )
    engine.add_image("sha256:oldimage", old_image())
    engine.loads_as("hostkeeper-coordinator:0.1.219", config_id())
    var at_least = answers2(Probed.failed("not yet"), Probed.running(v("0.1.219")))
    return World(
        download^,
        source^,
        FakeVerifier.good(nth_commit(7)),
        engine^,
        FakeProbe(Probed.running(v("0.1.218")), at_least^),
        FakePause(),
    )
