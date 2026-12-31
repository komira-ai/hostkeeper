# =============================================================================
# job_server.mojo -- the coordinator's read of the job server's metrics.
# =============================================================================
#
# The port of the read half of crates/hostkeeper-coordinator/src/job_server.rs (the address, `MetricsUrl`, is metrics_url.mojo,
# the HTTP exchange is http_get.mojo's `ClientFetch`, the text of the metrics is metrics_text.mojo, the run of reads is
# placements.mojo). With `--job-server-metrics-url`, every coordinator reads the job server's `GET /metrics` every `READ_EVERY`
# from its start on, and gives what it read to its `Placements`. A read that fails changes nothing: the hosts' runs stand as the
# last read left them, and the next read counts what grew meanwhile; it is logged at warning and is no alert of its own.
#
# Differences from the Rust:
# - `read_every`, which loops on tokio's interval, is `tick`: one read of the address the coordinator holds, which whatever
#   drives the coordinator's tasks calls every `READ_EVERY` seconds, the first at once. Without an address a tick does
#   nothing (the Rust loop waits for ever);
# - the exchange is the `Fetch` seam, which gives bytes: `read_job_server` checks that they are text (`NOT_TEXT`);
# - `refusing_hosts` answers the hosts that stand, by host id; the alert of each is `placements.refusing_hosts`.
# =============================================================================

from log import ArgStr, ArgU64, Field, debug, warn

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.metrics_text import parse
from hostkeeper_coordinator_groups.metrics_url import MetricsUrl
from hostkeeper_coordinator_groups.placements import HostRun
from hostkeeper_coordinator_groups.seams import Fetch, ReadError
from hostkeeper_coordinator_groups.text_bytes import is_utf8, text_of

comptime READ_EVERY_SECS: Int = 60
"""How often the coordinator reads the job server's metrics."""

comptime MAX_METRICS_BYTES: Int = 16 << 20
"""The most bytes of the metrics the coordinator reads."""


def read_text[F: Fetch](mut fetch: F, url: MetricsUrl, max_bytes: Int) raises ReadError -> String:
    """The text at `url`, of at most `max_bytes` bytes. Raises `ReadError`; `NOT_TEXT` for an answer that is not UTF-8."""
    var bytes = fetch.get(url.address(), max_bytes)
    if not is_utf8(bytes):
        raise ReadError(ReadError.NOT_TEXT)
    return text_of(bytes)


def read_job_server[B: Backend, F: Fetch](
    c: Coordinator[B], mut fetch: F, url: MetricsUrl
) raises ReadError -> Int:
    """Reads the job server's metrics at `url` once and takes what they say of the hosts, now; the number of hosts they list.
    Raises `ReadError`: nothing was taken."""
    var text = read_text(fetch, url, MAX_METRICS_BYTES)
    var reading = parse(text)
    c.placements.read(reading, c.core.now(), c.core.ops.unix_now())
    return len(reading.listed)


def refusing_hosts[B: Backend](c: Coordinator[B]) -> List[HostRun]:
    """The hosts that stand refusing the jobs that wait for them, by host id; a host the job server names by no host id is
    left out."""
    var out = List[HostRun]()
    var standing = c.placements.standing()
    for i in range(len(standing)):
        try:
            var id = HostId.parse(standing[i].host)
            out.append(HostRun(id^, standing[i].refusing.copy()))
        except:
            continue
    return out^


def tick[B: Backend, F: Fetch](c: Coordinator[B], mut fetch: F):
    """One turn of the loop that reads the job server's metrics: a read of the address the coordinator holds (nothing without
    one). A read that fails is logged at warning."""
    if not c.job_url:
        return
    try:
        var hosts = read_job_server(c, fetch, c.job_url.value())
        debug["the job server's metrics were read", "hostkeeper_coordinator_groups.job_server"](
            Field("hosts", ArgU64(UInt64(hosts)))
        )
    except e:
        warn[
            "the job server's metrics could not be read: the hosts' placements are read again at the next read",
            "hostkeeper_coordinator_groups.job_server",
        ](Field("why", ArgStr(String(e))))
