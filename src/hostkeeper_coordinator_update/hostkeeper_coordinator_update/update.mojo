# =============================================================================
# update.mojo -- the coordinator's update: the flags, the steps and the report.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update.rs (its `Flags`, `Error`,
# `run`, `update`, `steps`, `choose`, `inspect_old`, `running_version`,
# `fetch`, `image_ids` and `load`; the swap and the pruning are in
# replace.mojo). The machine that runs the coordinator's container rolls it
# forward to the newest published release by itself. In this order, one
# report line each: the target version (`--target-version`, else the newest
# published release tagged `vX.Y.Z`); the container must exist and run, and no
# `<name>-next` may exist; the running version (an older coordinator with no
# `/v1/version` is known by its image's tag); a marker `failed-v<target>`
# refuses the version; the image tarball, its bundle and `SHA256SUMS` are
# downloaded, the tarball must be the sum listed and its attestation must
# verify offline; the manifest and config digests are read from the tarball;
# the tarball is loaded and its id must be one of them; the new container is
# created from the rebased body, swapped for the old one and waited for; only
# a successful update removes old downloads.
#
# Deviations from the Rust: the flags are plain `String`s where the Rust has
# `PathBuf`s (a Mojo path is text); `GitHub`'s limit ends a run with a report
# line and no error, as in Rust (`update` never raises a WAIT). A tarball
# that is not JSON in its `index.json` says why in komira's json text, where
# the Rust says serde_json's.
# =============================================================================

from hostkeeper_config import Platform
from json import JsonValue, parse_json_bytes
from tar import TarEntry, TarReader

from hostkeeper_coordinator_update.contract import (
    COORDINATOR,
    Commit,
    REPO,
    SUMS,
    Signer,
    SumsLine,
    Version,
    bundle_of,
    image_name,
    sums_line,
)
from hostkeeper_coordinator_update.engine import CurlEngine, CurlProbe
from hostkeeper_coordinator_update.files import (
    IoError,
    discard_tree,
    file_sha256,
    is_dir,
    join,
    make_dir,
    make_dirs,
    move,
    path_exists,
    read_bytes,
    read_text,
)
from hostkeeper_coordinator_update.judge import judge
from hostkeeper_coordinator_update.ports import (
    Attestation,
    Engine,
    Exec,
    FetchError,
    Pause,
    PortError,
    Probe,
    Probed,
    Release,
    Releases,
    Verifier,
)
from hostkeeper_coordinator_update.rebase import create_body
from hostkeeper_coordinator_update.replace import (
    StepError,
    Swap,
    is_true,
    json_field,
    json_index,
    json_items,
    json_path,
    json_str,
    prune,
    replace,
)

comptime GH = "/usr/local/libexec/hostkeeper/gh"
"""The default of `--gh`: where the runbook installs the pinned `gh`, beside
the program."""

comptime TRUSTED_ROOT = "/usr/local/lib/hostkeeper/trusted_root.json"
"""The default of `--trusted-root`: where the runbook installs the Sigstore
trusted root."""

comptime GH_HOME = ".gh"
"""Where `gh` runs, in the download directory: its scratch home."""

comptime DOCKER_SOCKET = "/var/run/docker.sock"
"""The default of `--docker-socket`."""

comptime DEFAULT_CONTAINER = "hostkeeper-coordinator"
"""The default of `--container`."""

comptime PREFIX = "coordinator-update"
"""The start of every report line."""

comptime PART = ".part"
"""The scratch directory of a download in `v<version>/`: a download lands here
and is renamed into place whole, so a run that was killed never leaves a half
file that later runs trust."""


struct Flags(Copyable, Movable):
    """The flags of `hostkeeper-coordinator-update`."""

    var container: String
    """The coordinator's container."""
    var download_dir: String
    """Where release files are kept, in `v<version>/`; it must exist. A
    version that did not become ready leaves `failed-v<version>` here, whose
    text says why."""
    var docker_socket: String
    """Docker's unix socket."""
    var coordinator_url: String
    """The coordinator's private listener, `https://<host>[:<port>]`, whose
    `/v1/version` says which version runs."""
    var ca_file: String
    """The CA its certificate chains to."""
    var platform: Platform
    """The image to load: `linux-x86_64` or `linux-arm64`."""
    var target_version: Optional[Version]
    """The version to run (default: the newest published release)."""
    var ready_checks: UInt32
    """How many times to check that the new container is ready, at most."""
    var check_every_secs: UInt64
    """The seconds between two readiness checks."""
    var stop_timeout_secs: UInt64
    """The seconds the old container gets to stop before it is killed."""
    var curl: String
    """The `curl` program, which reaches docker and the coordinator."""
    var gh: String
    """The pinned `gh`, which checks each attestation offline."""
    var trusted_root: String
    """The Sigstore trusted root `gh` checks with."""
    var ca_bundle: String
    """The PEM file of the roots that GitHub's certificates must chain to."""
    var github_api_url: String
    """GitHub's API, which lists the releases."""
    var github_url: String
    """GitHub's site, which serves the release assets."""

    def __init__(
        out self,
        container: String,
        download_dir: String,
        docker_socket: String,
        coordinator_url: String,
        ca_file: String,
        platform: Platform,
        target_version: Optional[Version],
        ready_checks: UInt32,
        check_every_secs: UInt64,
        stop_timeout_secs: UInt64,
        curl: String,
        gh: String,
        trusted_root: String,
        ca_bundle: String,
        github_api_url: String,
        github_url: String,
    ):
        self.container = container.copy()
        self.download_dir = download_dir.copy()
        self.docker_socket = docker_socket.copy()
        self.coordinator_url = coordinator_url.copy()
        self.ca_file = ca_file.copy()
        self.platform = platform
        self.target_version = target_version.copy()
        self.ready_checks = ready_checks
        self.check_every_secs = check_every_secs
        self.stop_timeout_secs = stop_timeout_secs
        self.curl = curl.copy()
        self.gh = gh.copy()
        self.trusted_root = trusted_root.copy()
        self.ca_bundle = ca_bundle.copy()
        self.github_api_url = github_api_url.copy()
        self.github_url = github_url.copy()


struct UpdateError(Copyable, Equatable, Movable, Writable):
    """Why the update did not happen, or did not finish. It writes its text."""

    comptime REFUSED: Int = 0
    """The run refuses before it changes anything."""
    comptime FAILED: Int = 1
    """A change was begun and did not finish; the text says what stands."""
    comptime ENGINE: Int = 2
    """Docker, the coordinator or GitHub could not answer (a port's error)."""
    comptime RELEASE: Int = 3
    """A file could not be read or written (a file operation's error)."""
    comptime WAIT: Int = 4
    """GitHub's limit of requests without a token is used up. `update` never
    raises it: it ends the run with a report line, and the next run tries
    again."""

    var kind: Int
    """One of the five above."""
    var text: String
    """The message."""

    def __init__(out self, kind: Int, text: String):
        self.kind = kind
        self.text = text.copy()

    @staticmethod
    def refused(text: String) -> UpdateError:
        """The run refuses, with `text`."""
        return UpdateError(UpdateError.REFUSED, text)

    @staticmethod
    def failed(text: String) -> UpdateError:
        """A change was begun and did not finish, as `text` says."""
        return UpdateError(UpdateError.FAILED, text)

    @staticmethod
    def engine(e: PortError) -> UpdateError:
        """A port's error."""
        return UpdateError(UpdateError.ENGINE, String(e))

    @staticmethod
    def release(e: IoError) -> UpdateError:
        """A file operation's error."""
        return UpdateError(UpdateError.RELEASE, String(e))

    @staticmethod
    def wait(text: String) -> UpdateError:
        """The limit is used up, as `text` says."""
        return UpdateError(UpdateError.WAIT, text)

    @staticmethod
    def from_fetch(e: FetchError) -> UpdateError:
        """Rust's `From<FetchError>`: the limit is a WAIT, any other failure
        the port's error."""
        if e.kind == FetchError.RATE_LIMITED:
            return UpdateError.wait(e.text)
        return UpdateError.engine(e.failure)

    @staticmethod
    def from_step(e: StepError) -> UpdateError:
        """The error of the swap or the pruning, kind for kind."""
        if e.kind == StepError.FAILED:
            return UpdateError.failed(e.text)
        if e.kind == StepError.ENGINE:
            return UpdateError(UpdateError.ENGINE, e.text)
        return UpdateError(UpdateError.RELEASE, e.text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def said(text: String) -> String:
    """A report line: the prefix and `text`."""
    return String(PREFIX) + ": " + text


def run[
    S: Releases, V: Verifier, X: Exec & Copyable, Z: Pause
](flags: Flags, mut source: S, mut verifier: V, exec: X, mut pause: Z) raises UpdateError -> List[String]:
    """The program: `flags` over the real `curl`, through `exec`, the public
    releases `source` and the offline `verifier`."""
    if not is_dir(flags.download_dir):
        raise UpdateError.refused("--download-dir " + flags.download_dir + ": not a directory")
    var engine = CurlEngine(exec.copy(), flags.curl, flags.docker_socket, flags.download_dir)
    var probe = CurlProbe(exec.copy(), flags.curl, flags.coordinator_url, flags.ca_file)
    return update(source, verifier, engine, probe, pause, flags)


def field(value: JsonValue, path: List[String], what: String) raises UpdateError -> String:
    """The string at `path` in the JSON `value`, or the refusal that it is not
    there."""
    var found = json_path(value, path)
    var text = json_str(found)
    if not text:
        var dotted = String()
        for i in range(len(path)):
            if i > 0:
                dotted += "."
            dotted += path[i]
        raise UpdateError.refused(what + " has no " + dotted)
    return text.value().copy()


def update[
    S: Releases, V: Verifier, E: Engine, P: Probe, Z: Pause
](
    mut source: S, mut verifier: V, mut engine: E, mut probe: P, mut pause: Z, flags: Flags
) raises UpdateError -> List[String]:
    """One update (see the module): its report lines. A run that must wait for
    GitHub's limit (`UpdateError.WAIT`) ends here with its lines so far and
    the reason, and changes nothing."""
    var lines = List[String]()
    try:
        _steps(source, verifier, engine, probe, pause, flags, lines)
    except e:
        if e.kind == UpdateError.WAIT:
            lines.append(said(e.text + ": nothing changed; the next run tries again"))
            return lines^
        raise UpdateError(e.kind, e.text)
    return lines^


def _steps[
    S: Releases, V: Verifier, E: Engine, P: Probe, Z: Pause
](
    mut source: S,
    mut verifier: V,
    mut engine: E,
    mut probe: P,
    mut pause: Z,
    flags: Flags,
    mut lines: List[String],
) raises UpdateError:
    """The steps of `update`, each reporting to `lines`."""
    var name = flags.container.copy()
    var chosen = choose(source, flags.target_version)
    var target = chosen.version
    lines.append(said("target v" + String(target)))

    var old = inspect_old(engine, name)
    var id_path: List[String] = ["Id"]
    var image_path: List[String] = ["Image"]
    var old_id = field(old, id_path, "the container")
    var old_image = _image(engine, field(old, image_path, "the container"))
    var running = running_version(probe, old_image)
    var was = String("an unknown version")
    if running:
        was = "v" + String(running.value())
    lines.append(said(name + " runs " + was))
    if Bool(running) and running.value() >= target:
        lines.append(
            said("up to date: " + name + " runs " + was + ", which is at least v" + String(target) + "; nothing changed")
        )
        return

    if not old_image:
        raise UpdateError.refused(
            "the image of "
            + name
            + " is not in docker, so what it supplies cannot be told from what the container sets"
        )
    var dir = join(flags.download_dir, "v" + String(target))
    var marker = join(flags.download_dir, "failed-v" + String(target))
    var why = Optional[String]()
    try:
        why = Optional[String](read_text(marker))
    except:
        pass
    if why:
        raise UpdateError.refused(
            marker
            + " says v"
            + String(target)
            + " did not become ready on an earlier run: "
            + String(why.value().strip())
            + "; remove it to try v"
            + String(target)
            + " again"
        )
    var tar = fetch(source, verifier, flags, chosen.release, target, dir)
    lines.append(
        said(
            tar
            + " is the release's image: it matches "
            + String(SUMS)
            + " and its attestation verified offline from its bundle"
        )
    )
    var ids = image_ids(tar)
    lines.append(said("the tarball's manifest is " + ids.manifest + ", its config " + ids.config))
    var new_id = load(engine, tar, target, ids.manifest, ids.config)
    lines.append(said("docker loaded " + new_id))

    var body = JsonValue.null()
    try:
        body = create_body(old, old_image.value(), new_id)
    except e:
        raise UpdateError.refused(e.text)
    var swap = Swap(name.copy(), flags.download_dir.copy(), flags.ready_checks, flags.check_every_secs, flags.stop_timeout_secs)
    try:
        replace(engine, probe, pause, swap, old_id, body, target, was)
    except e:
        raise UpdateError.from_step(e)
    lines.append(
        said(
            name
            + " now runs v"
            + String(target)
            + " (was "
            + was
            + "); its command line, mounts and volumes are the old container's"
        )
    )
    var removed = List[Version]()
    try:
        removed = prune(flags.download_dir, target)
    except e:
        raise UpdateError.from_step(e)
    for i in range(len(removed)):
        lines.append(said("removed the downloads of v" + String(removed[i])))


@fieldwise_init
struct Chosen(Copyable, Movable):
    """The version to install and its release."""

    var version: Version
    """The version."""
    var release: Release
    """The release that is tagged with it."""


def choose[S: Releases](mut source: S, wanted: Optional[Version]) raises UpdateError -> Chosen:
    """The version to install and its release: `wanted`, else the newest
    published one."""
    var releases = List[Release]()
    try:
        releases = source.list(String(REPO))
    except e:
        raise UpdateError.from_fetch(e)
    var found = Optional[Chosen]()
    for i in range(len(releases)):
        if releases[i].draft:
            continue
        var version = Version.of_tag(releases[i].tag)
        if not version:
            continue
        var v = version.value()
        if wanted:
            # `find`: the first release of that version.
            if v == wanted.value() and not found:
                found = Optional[Chosen](Chosen(v, releases[i].copy()))
        elif not found or v >= found.value().version:
            # `max_by_key`: the last of the newest.
            found = Optional[Chosen](Chosen(v, releases[i].copy()))
    if not found:
        if wanted:
            raise UpdateError.refused(String(REPO) + " has no published release v" + String(wanted.value()))
        raise UpdateError.refused(String(REPO) + " has no published release")
    return found.value().copy()


def _container[E: Engine](mut engine: E, key: String) raises UpdateError -> Optional[JsonValue]:
    try:
        return engine.container(key)
    except e:
        raise UpdateError.engine(e)


def _image[E: Engine](mut engine: E, reference: String) raises UpdateError -> Optional[JsonValue]:
    try:
        return engine.image(reference)
    except e:
        raise UpdateError.engine(e)


def inspect_old[E: Engine](mut engine: E, name: String) raises UpdateError -> JsonValue:
    """The inspect of the running container `name`, refusing when it is absent
    or stopped, or when `<name>-next` exists."""
    var old = _container(engine, name)
    if not old:
        raise UpdateError.refused("no container " + name + " on this machine: deploy the coordinator first")
    var running: List[String] = ["State", "Running"]
    if not is_true(json_path(old.value(), running)):
        raise UpdateError.refused(
            "container "
            + name
            + " is not running: this program rolls a running coordinator forward and never starts a stopped one"
        )
    var next = name + "-next"
    if _container(engine, next):
        raise UpdateError.refused(
            "container "
            + next
            + " exists: an earlier run was cut short; read its logs (docker logs "
            + next
            + ") and remove it (docker rm "
            + next
            + ")"
        )
    return old.value().copy()


def running_version[P: Probe](mut probe: P, image: Optional[JsonValue]) raises UpdateError -> Optional[Version]:
    """The version the coordinator runs: its `/v1/version`; for one that has
    no such route, the version in its image's tag; none when neither says.

    A refusal when `/v1/version` cannot be read (no answer, another status):
    the same probe decides whether a new container is ready, so a run that
    went on would stop a coordinator that may well be up to date and then roll
    it back. Nothing is changed."""
    var probed = probe.version(Optional[Version]())
    if probed.kind == Probed.RUNNING:
        return Optional[Version](probed.version)
    if probed.kind == Probed.NOT_FOUND:
        var best = Optional[Version]()
        if not image:
            return best
        var tags = json_items(json_field(image.value(), "RepoTags"))
        var prefix = String(COORDINATOR) + ":"
        for i in range(len(tags)):
            var tag = json_str(tags[i])
            if not tag or not tag.value().startswith(prefix):
                continue
            var version = Optional[Version]()
            try:
                version = Optional[Version](Version.parse(String(tag.value()[byte = prefix.byte_length() :])))
            except:
                continue
            if not best or version.value() > best.value():
                best = version.copy()
        return best
    if probed.kind == Probed.OLDER:
        return Optional[Version]()
    raise UpdateError.refused(
        "the coordinator's version cannot be read ("
        + probed.why
        + "): check --coordinator-url and --ca-file; nothing changed"
    )


def fetch[
    S: Releases, V: Verifier
](
    mut source: S, mut verifier: V, flags: Flags, release: Release, target: Version, dir: String
) raises UpdateError -> String:
    """Downloads the image tarball, its bundle and `SHA256SUMS` into `dir` (a
    file already there is kept) and checks them: the sum, then the attestation
    offline from the bundle; the tarball's path."""
    try:
        make_dirs(dir, "make " + dir)
    except e:
        raise UpdateError.release(e)
    var name = image_name(target, flags.platform)
    var assets = List[String]()
    assets.append(name.copy())
    assets.append(bundle_of(name))
    assets.append(String(SUMS))
    for i in range(len(assets)):
        var asset = assets[i].copy()
        var to = join(dir, asset)
        if path_exists(to):
            continue
        var part = join(dir, PART)
        discard_tree(part)
        try:
            make_dir(part, "make " + part)
        except e:
            raise UpdateError.release(e)
        try:
            source.download(String(REPO), release.tag, asset, part)
        except e:
            if e.kind == FetchError.RATE_LIMITED:
                raise UpdateError.wait(e.text)
            raise UpdateError.refused("download " + asset + " of " + release.tag + ": " + String(e.failure))
        try:
            move(join(part, asset), to, "move " + asset + " into " + dir)
        except e:
            raise UpdateError.release(e)
        discard_tree(part)
    var tar = join(dir, name)
    var digest = String()
    try:
        digest = file_sha256(tar)
    except e:
        raise UpdateError.release(e)
    var sums_path = join(dir, SUMS)
    var sums = String()
    try:
        sums = read_text(sums_path)
    except e:
        raise UpdateError.release(e)
    var listed = Optional[SumsLine]()
    var sums_lines = sums.splitlines()
    for i in range(len(sums_lines)):
        var parsed = sums_line(String(sums_lines[i]))
        if Bool(parsed) and parsed.value().name == name:
            listed = parsed^
            break
    if not listed:
        raise UpdateError.refused(String(SUMS) + " does not list " + name)
    var want = listed.value().digest.copy()
    if want != digest:
        raise UpdateError.refused(name + ": its SHA-256 is " + digest + ", " + String(SUMS) + " says " + want)
    var commit = Commit(unchecked=String())
    try:
        commit = Commit.parse(release.commit)
    except e:
        raise UpdateError.refused(String(e))
    var signer = Signer.hostkeeper()
    var bundle = join(dir, bundle_of(name))
    var problems = List[String]()
    var verified = List[Attestation]()
    var failure = Optional[PortError]()
    try:
        verified = verifier.verify(signer, tar, Optional[String](bundle.copy()), commit)
    except e:
        failure = Optional[PortError](e.copy())
    judge(name + " (offline)", verified, failure, digest, signer, commit, problems)
    if len(problems) == 0:
        return tar
    var joined = String()
    for i in range(len(problems)):
        if i > 0:
            joined += "\n"
        joined += problems[i]
    raise UpdateError.refused(joined)


@fieldwise_init
struct ImageIds(Copyable, Movable):
    """The digests an image tarball names."""

    var manifest: String
    """The manifest digest its `index.json` names."""
    var config: String
    """The config digest that manifest names."""


struct _Tarball(Movable):
    """The members of a tarball, read in place: the reader owns the bytes, and
    each member is looked up by path (the last of a path that is there twice,
    as the Rust's map keeps)."""

    var tar: String
    var reader: TarReader
    var paths: List[String]
    var entries: List[TarEntry]

    def __init__(out self, tar: String, var reader: TarReader, var paths: List[String], var entries: List[TarEntry]):
        self.tar = tar.copy()
        self.reader = reader^
        self.paths = paths^
        self.entries = entries^

    def json(self, path: String) raises UpdateError -> JsonValue:
        """The member `path`, parsed as JSON."""
        var at = -1
        for i in range(len(self.paths)):
            if self.paths[i] == path:
                at = i
        if at < 0:
            raise UpdateError.refused(self.tar + ": " + path + " is missing")
        var data = List[UInt8]()
        data.extend(self.reader.data(self.entries[at]))
        try:
            return parse_json_bytes(data)
        except e:
            raise UpdateError.refused(self.tar + ": " + path + " is not JSON: " + String(e))


def _trim_dot_slash(path: String) -> String:
    """`path` without any leading `./` (Rust's `trim_start_matches("./")`)."""
    var out = path.copy()
    while out.startswith("./"):
        var rest = String(out[byte=2:])
        out = rest^
    return out^


def _digest_text(tar: String, value: JsonValue, what: String) raises UpdateError -> String:
    var digest = json_str(value)
    if not digest:
        raise UpdateError.refused(tar + ": " + what + " names no digest")
    return digest.value().copy()


def image_ids(tar: String) raises UpdateError -> ImageIds:
    """The manifest digest the tarball's `index.json` names, and the config
    digest that manifest names."""
    var bytes = List[UInt8]()
    try:
        bytes = read_bytes(tar)
    except e:
        raise UpdateError.release(e)
    var reader = TarReader(bytes^)
    var paths = List[String]()
    var entries = List[TarEntry]()
    try:
        while True:
            var next = reader.next()
            if not next:
                break
            var entry = next.value().copy()
            paths.append(_trim_dot_slash(entry.path_text()))
            entries.append(entry^)
    except:
        raise UpdateError.refused(tar + ": it is not a readable tar archive")
    var files = _Tarball(tar, reader^, paths^, entries^)
    var index = files.json("index.json")
    var manifests: List[String] = ["manifests"]
    var digest_key: List[String] = ["digest"]
    var manifest = _digest_text(
        tar, json_path(json_index(json_path(index, manifests), 0), digest_key), "index.json"
    )
    var blob = String(manifest)
    while blob.startswith("sha256:"):
        var rest = String(blob[byte=7:])
        blob = rest^
    var manifest_json = files.json("blobs/sha256/" + blob)
    var config_path: List[String] = ["config", "digest"]
    var config = _digest_text(tar, json_path(manifest_json, config_path), "the manifest")
    return ImageIds(manifest^, config^)


def load[
    E: Engine
](mut engine: E, tar: String, target: Version, manifest: String, config: String) raises UpdateError -> String:
    """Loads the tarball and returns the id of `hostkeeper-coordinator:<target>`,
    which must be the manifest digest or the config digest (the containerd
    image store reports one, the classic store the other)."""
    try:
        engine.load(tar)
    except e:
        raise UpdateError.engine(e)
    var reference = String(COORDINATOR) + ":" + String(target)
    var loaded = _image(engine, reference)
    var id = Optional[String]()
    if loaded:
        id = json_str(json_field(loaded.value(), "Id"))
    if Bool(id) and (id.value() == manifest or id.value() == config):
        return id.value().copy()
    var said_id = String("not there")
    if id:
        said_id = id.value().copy()
    raise UpdateError.refused(
        "the image docker loaded is not the verified one: "
        + reference
        + " is "
        + said_id
        + ", the tarball's manifest is "
        + manifest
        + " and its config "
        + config
    )
