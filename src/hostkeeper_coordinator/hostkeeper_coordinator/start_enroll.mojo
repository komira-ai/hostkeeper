# =============================================================================
# start_enroll.mojo -- the start of enrollment: the CA, the coordinator's server certificate file and the heartbeat listener's client CAs.
# =============================================================================
#
# The port of `setup` of crates/hostkeeper-coordinator/src/enrollment/setup.rs and of the enrollment arm of `build_on` (config.rs). `make_enrollment` opens the CA
# (`--ca-key-file`, its certificate beside it as `<ca-key-file>.cert`; `--ca-init` makes both when the key file does not exist), keeps the server certificate file
# (`--server-cert-file`) through `ServerFile.keep`, writes the file the heartbeat listener's client CAs come from, and answers the `Enrollment` over the records of the
# database.
#
# Differences from the Rust, stated:
#   * The enrollment store is the database's (`PgRecords`), always: the file store of `--enrollment-dir` is not served by this build.
#   * komira's `ServerTls` takes the client CAs as a FILE, where the Rust `ClientAuth.extra_roots` adds the enrollment CA to the roots in memory: the heartbeat
#     listener's client CAs are written, whole and at mode 0600 beside the server certificate file, as `<server-cert-file>.clients.pem` (the `--client-ca` file's text, then the
#     enrollment CA's certificate as PEM), every time the start runs.
#   * The CA's key and certificate are written with the modes the Rust writes them (0600 and 0644, a temporary file beside each, fsync, rename). The key file is read with
#     the trusted open of hostkeeper_wire.secret (mode 0600 or 0400 of the running user), whose text names `--ca-key-file`.
#   * The renewal of the server certificate (`ServerCertRenewal`, the reload tick's `ServerRenewal`) loads the CA from its files and opens an enrollment store of its own over the
#     database for the serial, where the Rust `Enrollment::renew_server` uses the enrollment's; the request expiry (`ExpirySweep`, the job `request-expiry`) likewise holds a
#     store and an ops port of its own over the same database.
#   * `Enrollment.with_host_role_uri_prefix` and `Coordinator.record_unrecorded` are not ported here: the Mojo enrollment reads the prefixes where it needs them and keeps no
#     record of approvals to make again.
# =============================================================================

from std.os.path import exists

from std.memory import ArcPointer

from log import ArgStr, Field, error, info
from sync import SpinMutex

from hostkeeper_config.ip import IpAddr
from hostkeeper_coordinator_enrollment.enrollment import Enrollment
from hostkeeper_coordinator_enrollment.expiry import expire_requests_in
from hostkeeper_coordinator_enrollment.random import OsRandom
from hostkeeper_coordinator_enrollment.server_file import ServerFile, pem
from hostkeeper_coordinator_store.pg_records import PgRecords
from hostkeeper_coordinator_store.postgres import Postgres
from hostkeeper_enrollment.issue import Ca
from hostkeeper_enrollment.key import CaError, CaFiles
from hostkeeper_enrollment.records import DEFAULT_MAX_PENDING, Records
from hostkeeper_enrollment.store_core import EnrollmentStore
from hostkeeper_enrollment.validity import SystemClock
from hostkeeper_steps._sys import read_file, read_text, write_atomic, write_private
from hostkeeper_wire.secret import read_secret

from hostkeeper_coordinator.enrollment_ops import CoreOps
from hostkeeper_coordinator.jobs import RequestExpiry
from hostkeeper_coordinator.store_open import WallClock
from hostkeeper_coordinator.ticks import ServerRenewal
from hostkeeper_coordinator.start_error import StartError

comptime _MODULE = "hostkeeper_coordinator.start_enroll"

comptime CA_CERT_SUFFIX: StaticString = ".cert"
"""What is added to the CA key file's path to name the CA certificate's."""
comptime CLIENTS_SUFFIX: StaticString = ".clients.pem"
"""What is added to the server certificate file's path to name the file of the heartbeat listener's client CAs."""
comptime MAX_KEY_BYTES: UInt64 = 64 * 1024
"""The most the CA's key file may hold."""

comptime Store = Postgres[WallClock]
"""The production store."""
comptime ProdEnrollment = Enrollment[PgRecords[WallClock], SystemClock, CoreOps[Store], OsRandom]
"""The production enrollment."""


def ca_certificate_path(key: String) -> String:
    """The CA certificate's path: the key file's with `.cert` added."""
    return key + String(CA_CERT_SUFFIX)


def clients_path(server_cert: String) -> String:
    """The file of the heartbeat listener's client CAs: the server certificate file's path with `.clients.pem` added."""
    return server_cert + String(CLIENTS_SUFFIX)


def _split(path: String) -> Tuple[String, String]:
    """The directory and the file name of `path` (the directory is `.` for a bare name)."""
    var found = path.rfind("/")
    if not found:
        return (String("."), path.copy())
    var at = found.value()
    if at == 0:
        return (String("/"), String(path[byte=1:]))
    return (String(path[byte=:at]), String(path[byte=at + 1 :]))


def _wrong(flag: String, path: String, why: String) -> StartError:
    return StartError.enrollment(flag + " " + path + ": " + why)


def open_ca(key: String, ca_init: Bool) raises StartError -> Ca[SystemClock]:
    """Opens the CA `key` names, or makes it with `--ca-init` when the key file does not exist (the key file at mode 0600, its certificate beside it at 0644).

    Raises `StartError.enrollment`: the CA is missing and `ca_init` is not given (`--ca-key-file: <path> does not exist; start once with --ca-init to make the CA (every
    daemon config pins its certificate)`), a file is refused, or one cannot be written."""
    var certificate = ca_certificate_path(key)
    if not exists(key):
        if not ca_init:
            raise StartError.enrollment(
                String(
                    "--ca-key-file: ",
                    key,
                    " does not exist; start once with --ca-init to make the CA (every daemon config pins its certificate)",
                )
            )
        var made: Ca[SystemClock]
        try:
            made = Ca[SystemClock].make(SystemClock())
        except e:
            raise StartError.enrollment(String("--ca-key-file: ", e))
        try:
            write_private(key, Span(made.key_pkcs8_der()))
            var parts = _split(certificate)
            write_atomic(parts[0], parts[1], Span(made.bundle().certificate_der()))
        except e:
            raise StartError.enrollment(String("--ca-key-file: ", e))
        info["the enrollment CA", _MODULE](Field("ca_sha256", ArgStr(made.bundle().sha256_hex())))
        return made^
    var opened = load_ca(key)
    info["the enrollment CA", _MODULE](Field("ca_sha256", ArgStr(opened.bundle().sha256_hex())))
    return opened^


def load_ca(key: String) raises StartError -> Ca[SystemClock]:
    """Loads the CA `key` names (its certificate beside it), which exists. Raises `StartError.enrollment` with the reason."""
    var certificate = ca_certificate_path(key)
    var files = CaFiles(key.copy(), certificate.copy())
    var key_der: List[UInt8]
    try:
        key_der = read_secret(key, "--ca-key-file", MAX_KEY_BYTES)
    except e:
        raise StartError.enrollment(String(e))
    var cert_der: List[UInt8]
    try:
        cert_der = read_file(certificate)
    except e:
        raise StartError.enrollment(String("--ca-key-file: ", certificate, ": ", e))
    var opened: Ca[SystemClock]
    try:
        opened = Ca[SystemClock].load(files, key_der, cert_der, SystemClock())
    except e:
        raise StartError.enrollment(String("--ca-key-file: ", e))
    return opened^


def keep_server_file[
    R: Records
](
    path: String,
    names: List[String],
    ips: List[IpAddr],
    ca: Ca[SystemClock],
    mut store: EnrollmentStore[R],
    now_unix: UInt64,
) raises StartError -> ServerFile:
    """Reads the server certificate file at `path` (none when it does not exist), makes it again when it is due or names other names than `names` and `ips`, and writes
    it (mode 0600, whole) when it was made. Raises `StartError.enrollment` (`--server-cert-file <path>: <why>`)."""
    var current = Optional[List[UInt8]]()
    if exists(path):
        try:
            current = Optional[List[UInt8]](read_file(path))
        except e:
            raise _wrong("--server-cert-file", path, String(e))
    var kept: ServerFile
    try:
        kept = ServerFile.keep(current, names, ips, ca, store, now_unix)
    except e:
        raise _wrong("--server-cert-file", path, String(e))
    if kept.renewed:
        try:
            write_private(path, Span(kept.pem))
        except e:
            raise _wrong("--server-cert-file", path, String(e))
    return kept^


def make_enrollment(
    store: Store,
    var ops: CoreOps[Store],
    ca_key: String,
    ca_init: Bool,
    server_cert: String,
    client_ca: String,
    dns_names: List[String],
    ips: List[IpAddr],
    max_pending: Optional[UInt64],
    request_ttl_secs: UInt64,
    host_validity_secs: UInt64,
    now_unix: UInt64,
) raises StartError -> ProdEnrollment:
    """The enrollment of the coordinator: the CA opened or made, the server certificate file at `server_cert` made again when it is missing, is due or names other
    names than `dns_names` and `ips`, and the heartbeat listener's client CAs (`client_ca`'s text and the CA's certificate) written to `clients_path(server_cert)`.

    Raises `StartError.enrollment` with the reason."""
    var ca = open_ca(ca_key, ca_init)
    var enrollment_store = EnrollmentStore[PgRecords[WallClock]](PgRecords[WallClock].over(store))
    _ = keep_server_file(server_cert, dns_names, ips, ca, enrollment_store, now_unix)
    # The client CAs of the heartbeat listener: the `--client-ca` file's text, then the enrollment CA's certificate.
    var roots: String
    try:
        roots = read_text(client_ca)
    except e:
        raise StartError.tls(String("read ", client_ca, ": ", e))
    if not roots.endswith("\n"):
        roots += "\n"
    try:
        roots += pem("CERTIFICATE", Span(ca.bundle().certificate_der()))
        write_private(clients_path(server_cert), Span(roots.as_bytes()))
    except e:
        raise _wrong("--server-cert-file", server_cert, String(e))
    var enrollment = Enrollment[PgRecords[WallClock], SystemClock, CoreOps[Store], OsRandom](
        enrollment_store^, ca^, SystemClock(), ops^, OsRandom()
    )
    enrollment = enrollment^.with_request_ttl(request_ttl_secs).with_host_validity_secs(host_validity_secs)
    if max_pending:
        var most = max_pending.value()
        var n = DEFAULT_MAX_PENDING
        if most <= UInt64(Int.MAX):
            n = Int(most)
        else:
            n = Int.MAX
        enrollment = enrollment^.with_max_pending(n)
    return enrollment^


struct ServerCertRenewal(ServerRenewal):
    """The reload tick's look at the server certificate file: made again when it is due or names other names than the flags (`ServerFile.keep`), written whole."""

    var _store: Store
    var _ca_key: String
    var _path: String
    var _names: List[String]
    var _ips: List[IpAddr]

    def __init__(out self, store: Store, var ca_key: String, var path: String, var names: List[String], var ips: List[IpAddr]):
        self._store = store.copy()
        self._ca_key = ca_key^
        self._path = path^
        self._names = names^
        self._ips = ips^

    def renew_server(mut self):
        try:
            var ca = load_ca(self._ca_key)
            var records = EnrollmentStore[PgRecords[WallClock]](PgRecords[WallClock].over(self._store))
            _ = keep_server_file(self._path, self._names, self._ips, ca, records, SystemClock().now_unix())
        except why:
            error["the server certificate could not be looked at; the one in use is still served", _MODULE](
                Field("why", ArgStr(String(why)))
            )


struct MaybeRenewal(ServerRenewal):
    """The renewal when the coordinator has enrollment, else nothing."""

    var _renewal: Optional[ServerCertRenewal]

    def __init__(out self):
        self._renewal = Optional[ServerCertRenewal]()

    def __init__(out self, var renewal: ServerCertRenewal):
        self._renewal = Optional[ServerCertRenewal](renewal^)

    def renew_server(mut self):
        if self._renewal:
            self._renewal.value().renew_server()


struct _ExpiryCell(Movable):
    var mutex: SpinMutex
    var records: EnrollmentStore[PgRecords[WallClock]]
    var ops: CoreOps[Store]
    var ttl_secs: UInt64

    def __init__(out self, var records: EnrollmentStore[PgRecords[WallClock]], var ops: CoreOps[Store], ttl_secs: UInt64):
        self.mutex = SpinMutex()
        self.records = records^
        self.ops = ops^
        self.ttl_secs = ttl_secs


struct ExpirySweep(RequestExpiry):
    """The job `request-expiry`: the requests no operator approved within the request TTL expire, each audited `request_expired`."""

    var _cell: Optional[ArcPointer[_ExpiryCell]]

    def __init__(out self):
        """No enrollment: nothing expires."""
        self._cell = Optional[ArcPointer[_ExpiryCell]]()

    def __init__(out self, store: Store, var ops: CoreOps[Store], ttl_secs: UInt64):
        """The sweep of the requests in the database of `store`, audited through `ops`."""
        var records = EnrollmentStore[PgRecords[WallClock]](PgRecords[WallClock].over(store))
        self._cell = Optional[ArcPointer[_ExpiryCell]](ArcPointer[_ExpiryCell](_ExpiryCell(records^, ops^, ttl_secs)))

    def expire_requests(self):
        if not self._cell:
            return
        var cell = self._cell.value().copy()
        cell[].mutex.lock()
        _ = expire_requests_in(cell[].records, cell[].ops, SystemClock().now_unix(), cell[].ttl_secs)
        cell[].mutex.unlock()
