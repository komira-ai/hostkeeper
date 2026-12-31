# =============================================================================
# entry.mojo -- the entry an order carries and the checks the daemon makes of it on receipt, before it asks the package port
# for a byte (packages.md sections 3.3 and 4.4).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/entry.rs.
#
# The daemon decides the installers it announces at its start, and adds the host's native one once a repository set the
# coordinator pushed gave it an entry: the heartbeat lists them and the receipt check below judges an entry against the same
# list, so the two never differ. `check` runs in this order:
#
#   | Check                                                                          | Answer                                      |
#   |--------------------------------------------------------------------------------|---------------------------------------------|
#   | the entry's digest is not the order's `package_digest`                         | refused `order_invalid`                     |
#   | a location of the artifact or the attestation breaks the grammar of a store    | refused `order_invalid`                     |
#   | name or of a locator                                                           |                                             |
#   | a `macos-pkg` entry carries an attestation                                     | refused `order_invalid`                     |
#   | the manifest needs a newer daemon (`min_hostkeeper`)                           | refused `daemon_too_old`                    |
#   | the installer is not one the daemon announces                                  | `Deferred` for `NOT_LISTED_RETRY_SECS`,     |
#   |                                                                                | reason `installer_not_listed`               |
#   | the manifest breaks a rule of its installer, or there is none                  | refused `manifest_invalid`                  |
#   | an artifact installer's entry names a repository or a package version, or a    | refused `order_invalid`                     |
#   | repository installer's names a location, bytes or an attestation               |                                             |
#   | a repository installer's entry names no repository                             | `Deferred` for `COORDINATOR_TOO_OLD_RETRY_  |
#   |                                                                                | SECS`, reason `coordinator_too_old`         |
#
# A refusal is reported `failed` with its token; `order_invalid` and `manifest_invalid` are reported of class `release`, before
# the commit point. Nothing is fetched and nothing is written for any answer here.
#
# Deviations from the Rust:
#   * `check` raises the `Reply` to give (`raises Reply`) where Rust returns `Err(Reply)`.
#   * `location_defect` is public (no leading underscore) for the tests; Rust keeps it private.
# =============================================================================

from hostkeeper_config import HostkeeperVersion, Platform, ServiceName, debug_str
from hostkeeper_hook import Verdict
from hostkeeper_install.repository import judge_kind
from hostkeeper_install.repository_outcome import Reason
from hostkeeper_proto.release import Location, Target
from hostkeeper_release.grammar import check_locator, is_store_name
from hostkeeper_release.installer import Installer
from hostkeeper_release.receipt import Daemon, ReceiptError, check_receipt

from hostkeeper_daemon.order_types import PackageDigest
from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply

comptime MACOS_PKG_ATTESTED = "a macos-pkg entry carries an attestation, which no host checks: its pin and its signature are the whole check"
"""The refusal of a `macos-pkg` entry that carries an attestation: its pin and the package's signature are the whole check, and
an attestation nobody checks must not look checked."""

comptime NOT_LISTED_RETRY_SECS: UInt64 = 1
"""The seconds an order for an installer the daemon does not list is deferred for. One second keeps the daemon's own deferral
book from declining the same version's next entry, which the coordinator picks again at the next beat."""

comptime COORDINATOR_TOO_OLD_RETRY_SECS: UInt64 = 300
"""The seconds an order whose repository entry names no repository is deferred for. Only a coordinator that dropped the field
sends such an entry and an operator upgrades it, so the same entry comes back until then: the coordinator waits at least this
long (its own backoff grows from there) before it orders the host again."""


def location_defect(location: Location) -> Optional[String]:
    """Why a location breaks the grammar, or none when it keeps it."""
    if not is_store_name(location.store):
        return Optional[String]("the store name " + debug_str(location.store) + " is not a store name")
    try:
        check_locator(location.locator)
    except e:
        return Optional[String]("the locator " + debug_str(location.locator) + " " + String(e))
    return Optional[String]()


def _invalid(detail: String) -> Reply:
    """The refusal `order_invalid` with `detail`."""
    return Reply.refused(Refusal.ORDER_INVALID, detail)


def _deferred(retry_secs: UInt64, refusal: Refusal) -> Reply:
    """The order deferred for `retry_secs`, with the token of `refusal` as its reason."""
    return Reply.finished(
        Verdict.deferred(Optional[UInt64](retry_secs)), Optional[String](refusal.token()), False
    )


def _first_defect(entry: Target) -> Optional[String]:
    """The first defect of a location of the entry's artifact, then of its attestation's."""
    for location in entry.locations:
        var defect = location_defect(location)
        if defect:
            return defect^
    if entry.attestation:
        for location in entry.attestation.value().locations:
            var defect = location_defect(location)
            if defect:
                return defect^
    return Optional[String]()


def check(
    running: HostkeeperVersion,
    installers: List[Installer],
    service: ServiceName,
    digest: PackageDigest,
    entry: Target,
) raises Reply:
    """Checks the entry `entry` of an order for `service` whose package digest is `digest`, for a daemon of version `running` that
    announces `installers`, as the table of the header says. The raised `Reply` is the reply to give, with nothing fetched or
    written."""
    if entry.digest != digest.as_str():
        raise _invalid(
            "the entry's digest " + debug_str(entry.digest) + " is not the order's package_digest " + String(digest)
        )
    var defect = _first_defect(entry)
    if defect:
        raise _invalid("the entry names a location where " + defect.value())
    if entry.installer == Installer.MACOS_PKG.as_str() and Bool(entry.attestation):
        raise _invalid(String(MACOS_PKG_ATTESTED))
    var daemon = Daemon(Platform.current(), running.copy(), installers.copy())
    var installer: Installer
    try:
        installer = check_receipt(service, entry, daemon)
    except error:
        if error.kind == ReceiptError.DAEMON_TOO_OLD:
            raise Reply.refused(Refusal.DAEMON_TOO_OLD, String(error))
        if error.kind == ReceiptError.INSTALLER_NOT_LISTED:
            raise _deferred(NOT_LISTED_RETRY_SECS, Refusal.INSTALLER_NOT_LISTED)
        raise Reply.refused(Refusal.MANIFEST_INVALID, String(error))
    try:
        judge_kind(installer, entry)
    except failure:
        if failure.reason() == Reason.COORDINATOR_TOO_OLD:
            raise _deferred(COORDINATOR_TOO_OLD_RETRY_SECS, Refusal.COORDINATOR_TOO_OLD)
        raise _invalid(failure.detail())
