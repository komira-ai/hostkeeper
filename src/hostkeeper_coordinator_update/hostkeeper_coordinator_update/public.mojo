# =============================================================================
# public.mojo -- the published releases of hostkeeper, read over plain HTTPS
# with no token.
# =============================================================================
#
# The port of crates/xtask/src/coordinator_update/public.rs (without its
# `UreqWeb`, which is web.mojo). hostkeeper's repository is public, so its
# release list and its release assets need no login.
#
# - The list is GitHub's `GET <api>/repos/<repo>/releases?per_page=100`, once a
#   run. Its body and its `ETag` are kept in the download directory
#   (`releases.json`, `releases.etag`), and the next run asks with
#   `If-None-Match`: a `304 Not Modified` is answered from the kept body, with
#   nothing downloaded again. A `200` replaces the kept pair: the old `ETag` is
#   removed first and the new one written last, so an `ETag` is never kept
#   beside another body.
# - An asset is `GET <site>/<repo>/releases/download/<tag>/<name>`, the public
#   download URL, following its redirects (to GitHub's storage), `https://`
#   only.
# - GitHub limits requests without a token by address (60 an hour to its API).
#   A `429`, or a `403` that says the limit is used up
#   (`x-ratelimit-remaining: 0`, or a `Retry-After`), is
#   `FetchError.RATE_LIMITED`: the run waits for the next timer tick, with
#   nothing changed. Any other answer than the ones above is
#   `FetchError.FAILED`.
#
# What it fetches is trusted only after its sum and its attestation are
# checked. Rust's `Web` writes the body into a `&mut dyn Write`; the `Web` of
# ports.mojo takes the new file `to_file` instead, which `download` names.
# =============================================================================

from json import JsonValue, parse_json_bytes

from hostkeeper_coordinator_update.files import link_meta, join, move, read_bytes, read_text, remove_if_there, write_new
from hostkeeper_coordinator_update.github import releases_of
from hostkeeper_coordinator_update.ports import (
    Answer,
    FetchError,
    Get,
    Head,
    PortError,
    Release,
    Releases,
    Web,
)

comptime API = "https://api.github.com"
"""GitHub's API, whose release list the updater reads."""
comptime SITE = "https://github.com"
"""GitHub's site, whose public download URLs serve the release assets."""
comptime LIST = "releases.json"
"""The kept body of the last release list GitHub sent."""
comptime ETAG = "releases.etag"
"""The `ETag` GitHub sent with it."""
comptime MAX_LIST_BYTES: UInt64 = 16 << 20
"""The most bytes of a release list (100 releases, each with its assets)."""
comptime USER_AGENT = "hostkeeper-coordinator-update"
"""What the client calls itself: GitHub's API refuses a request without a
`User-Agent`."""
comptime API_JSON = "application/vnd.github+json"
"""The media type of GitHub's REST API."""
comptime ASSET_TYPE = "application/octet-stream"
"""What an asset download asks for."""
comptime MAX_REDIRECTS = 5
"""The most redirects a request follows."""
comptime CA_BUNDLE = "/etc/ssl/certs/ca-certificates.crt"
"""The default of `--ca-bundle`: the Debian family's CA bundle, as
`pxe update-hook prepare` takes it. A file, not the system's store as a
library finds it, so that no environment variable (`SSL_CERT_FILE`) decides
what is trusted."""
comptime BEGIN_CERTIFICATE = "-----BEGIN CERTIFICATE-----"
"""The line that starts a certificate of a PEM text."""
comptime NO_CERTIFICATE = "no certificate could be read"
"""Why a PEM text is refused when it holds no certificate."""


@fieldwise_init
struct _Kept(Copyable, Movable):
    """The kept `ETag` and body of the last list."""

    var etag: String
    """The `ETag`, trimmed."""
    var body: List[UInt8]
    """The list's bytes."""


def _part_of(path: String) -> String:
    return path + ".part"


def _write_whole(path: String, bytes: List[UInt8]) raises PortError:
    """Writes `bytes` to `path` whole: to `<path>.part` first, then moved into
    place."""
    var what = "write " + path
    var part = _part_of(path)
    try:
        remove_if_there(part, what)
        write_new(part, Span(bytes), what)
        move(part, path, what)
    except e:
        raise PortError(e.what, e.why)


def _remove_if_there(path: String) raises PortError:
    """Removes `path`; one that is not there is what is wanted."""
    try:
        remove_if_there(path, "remove " + path)
    except e:
        raise PortError(e.what, e.why)


def _something_at(path: String) -> Bool:
    """Whether anything is at `path`, a link to nothing included."""
    try:
        _ = link_meta(path)
        return True
    except:
        return False


def _discard(path: String):
    """Removes `path`, whatever is wrong with it."""
    try:
        remove_if_there(path, "remove " + path)
    except:
        pass


def _parse(body: List[UInt8], what: String) raises PortError -> JsonValue:
    """The JSON of `body`. Rust names serde_json's text after `not JSON: `;
    here it is komira json's."""
    try:
        return parse_json_bytes(body)
    except e:
        raise PortError(what, "not JSON: " + String(e))


def refusal(what: String, head: Head) -> FetchError:
    """The error of an answer that is not what was asked for:
    `FetchError.RATE_LIMITED` when it says the limit is used up, else
    `FetchError.FAILED` with its status."""
    var used_up = (Bool(head.remaining) and head.remaining.value() == "0") or Bool(head.retry_after)
    var limited = head.status == 429 or (head.status == 403 and used_up)
    if not limited:
        return FetchError.failed(PortError(what, "HTTP " + String(head.status)))
    var when = String()
    if head.reset:
        when += ", reset at " + head.reset.value() + " (Unix time)"
    if head.retry_after:
        when += ", retry after " + head.retry_after.value() + " seconds"
    return FetchError.rate_limited(
        "GitHub's limit of requests without a token is used up (" + what + ": HTTP " + String(head.status) + when + ")"
    )


def roots(path: String) raises PortError -> String:
    """The PEM text of `--ca-bundle`, which holds at least one certificate:
    the roots a `Web` of a host trusts."""
    var what = "--ca-bundle " + path
    var text = String()
    try:
        text = read_text(path)
    except e:
        raise PortError(what, e.why)
    if text.find(BEGIN_CERTIFICATE).or_else(-1) < 0:
        raise PortError(what, NO_CERTIFICATE)
    return text^


struct PublicReleases[W: Web](Releases, Movable):
    """`Releases` over GitHub's public URLs (see the module)."""

    var web: Self.W
    """Sends the GETs; a test reads what a fake recorded."""
    var api: String
    """GitHub's API, `https://<host>[:<port>]` (`API`)."""
    var site: String
    """GitHub's site, `https://<host>[:<port>]` (`SITE`)."""
    var cache: String
    """Where the last list and its `ETag` are kept: the download
    directory."""

    def __init__(out self, var web: Self.W, api: String, site: String, cache: String):
        self.web = web^
        self.api = api.copy()
        self.site = site.copy()
        self.cache = cache.copy()

    def _kept(self) -> Optional[_Kept]:
        """The kept `ETag` and body, when both are there."""
        try:
            var etag = read_text(join(self.cache, ETAG))
            var body = read_bytes(join(self.cache, LIST))
            return Optional[_Kept](_Kept(String(etag.strip()), body^))
        except:
            return Optional[_Kept]()

    def _keep(self, etag: Optional[String], body: List[UInt8]) raises PortError:
        """Keeps `body` and, when GitHub sent one, its `etag` (see the module
        for the order)."""
        var etag_path = join(self.cache, ETAG)
        _remove_if_there(etag_path)
        _write_whole(join(self.cache, LIST), body)
        if etag:
            var bytes = List[UInt8]()
            var text = etag.value().copy()
            var raw = text.as_bytes()
            for i in range(len(raw)):
                bytes.append(raw[i])
            _write_whole(etag_path, bytes)

    def _ask(mut self, get: Get, to_file: Optional[String]) raises FetchError -> Answer:
        try:
            return self.web.get(get, to_file)
        except e:
            raise FetchError.failed(e)

    def list(mut self, repo: String) raises FetchError -> List[Release]:
        """Every release of `repo`, drafts included: from the answer to the
        list request, or from the kept list when GitHub says it has not
        changed."""
        var url = self.api + "/repos/" + repo + "/releases?per_page=100"
        var what = "GET " + url
        var kept = self._kept()
        var if_none_match = Optional[String]()
        if kept:
            if_none_match = Optional[String](kept.value().etag.copy())
        var get = Get(url.copy(), String(API_JSON), if_none_match^, Optional[UInt64](MAX_LIST_BYTES))
        var answer = self._ask(get, Optional[String]())
        var body = List[UInt8]()
        if answer.head.status == 200:
            try:
                self._keep(answer.head.etag, answer.body)
            except e:
                raise FetchError.failed(e)
            body = answer.body.copy()
        elif answer.head.status == 304 and Bool(kept):
            body = kept.value().body.copy()
        else:
            raise refusal(what, answer.head)
        try:
            return releases_of(_parse(body, what), what)
        except e:
            raise FetchError.failed(e)

    def download(mut self, repo: String, tag: String, name: String, dir: String) raises FetchError:
        """Writes the asset `name` of the release `tag` to `<dir>/<name>`,
        which must not be there; an error leaves no `<dir>/<name>`."""
        var url = self.site + "/" + repo + "/releases/download/" + tag + "/" + name
        var what = "GET " + url
        var path = join(dir, name)
        # Rust's `File::create_new` refuses a file that is there with its io
        # error's text; the web port creates the file itself, so the check is
        # made here, and the web port's exclusive create is the guard against
        # a race.
        if _something_at(path):
            raise FetchError.failed(PortError("create " + path, "File exists"))
        var get = Get(url.copy(), String(ASSET_TYPE), Optional[String](), Optional[UInt64]())
        var answer = Answer(Head.of(0), List[UInt8]())
        try:
            answer = self.web.get(get, Optional[String](path.copy()))
        except e:
            # What is there is not the asset; the directory it is in is
            # discarded either way.
            _discard(path)
            raise FetchError.failed(e)
        if answer.head.status != 200:
            _discard(path)
            raise refusal(what, answer.head)
