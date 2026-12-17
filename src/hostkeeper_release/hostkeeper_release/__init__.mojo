"""`hostkeeper_release`: the checks of a release's targets and manifests (`hostkeeper.release.v1`) and of the package
repositories, in Mojo (docs/design/mojo-hostkeeper.md, step H3). The port of the Rust crate `hostkeeper-release`.

Modules:
  - limits: the bounds of a release.
  - grammar: the grammars of names, digests and locators.
  - installer: `Installer`.
  - manifest_error: `ManifestError`, the refusals of a manifest.
  - manifest: the manifest rules.
  - readiness: the readiness policy.
  - receipt: what the daemon checks on receipt.
  - staged: what the daemon checks of the staged tree.
  - target_error: `TargetError` and `EntryError`.
  - target: the targets of a set.
  - keyring: the fingerprints of an OpenPGP keyring.
  - registry: package repositories.
  - registry_files: the files a host holds for a set and their digest.
  - descriptor: the repository descriptor.
"""

from hostkeeper_release.limits import (
    MAX_ENTRIES,
    MAX_LOCATIONS,
    MAX_LOCATOR_BYTES_PER_ENTRY,
    MAX_ENTRY_BYTES,
    MAX_ATTESTATION_BYTES,
    MAX_MANIFEST_BYTES,
    MAX_RUN,
    MAX_PLACE,
    MAX_PARAMS,
    MAX_CONTAINERS,
    MAX_INSTALLER_SECS,
    MIN_HOST_PORT,
)
from hostkeeper_release.grammar import (
    MAX_RELEASE_NAME,
    MAX_LOCATOR,
    MAX_PACKAGE,
    is_sha256,
    is_installer_name,
    is_store_name,
    is_repository_name,
    is_package_version,
    is_package_name,
    LocatorError,
    check_locator,
)
from hostkeeper_release.installer import (
    ARCHIVE_INSTALLER,
    UnknownInstaller,
    Installer,
)
from hostkeeper_release.manifest_error import (
    ManifestError,
)
from hostkeeper_release.manifest import (
    PLACE_UNIT,
    PLACE_FILE,
    check_manifest,
    check_manifest_for,
    check_hook_of,
    min_hostkeeper,
)
from hostkeeper_release.readiness import (
    MIN_RESTART_AFTER_SECS,
    MAX_RESTART_AFTER_SECS,
    MIN_RESTARTS_PER_HOUR,
    MAX_RESTARTS_PER_HOUR,
    DEFAULT_RESTARTS_PER_HOUR,
    ReadinessPolicy,
    check_readiness,
    readiness_of,
)
from hostkeeper_release.receipt import (
    Daemon,
    ReceiptError,
    check_receipt,
)
from hostkeeper_release.staged import (
    TreeEntry,
    TreeProblem,
    StagedError,
    StagedTree,
    check_staged,
)
from hostkeeper_release.target_error import (
    EntryError,
    TargetError,
)
from hostkeeper_release.target import (
    SELF_SERVICE,
    is_repository_entry,
    is_native_entry,
    check_targets,
    check_entry,
)
from hostkeeper_release.keyring import (
    KeyringError,
    Key,
    keyring_keys,
    keyring_user_ids,
    keyring_sha256,
)
from hostkeeper_release.registry import (
    KIND_APT,
    REPOSITORIES_DIR,
    MIRROR_DIR,
    ACCESS_PUBLIC,
    ACCESS_HOSTS,
    MAX_CREDENTIAL_PATH,
    MAX_REPOSITORIES,
    MAX_SET,
    MAX_SUITES,
    MAX_COMPONENTS,
    MAX_FINGERPRINTS,
    MAX_KEYRING,
    MAX_URI,
    KEYRING_SUFFIX,
    SOURCES_SUFFIX,
    channel,
    channels,
    is_private,
    mirror_uri,
    keyring_file,
    RepositoryError,
    RepositorySetError,
    is_base_uri,
    check_repository,
    check_repository_set,
    conflict,
    for_host,
)
from hostkeeper_release.registry_files import (
    HostFile,
    render,
    repositories_digest,
)
from hostkeeper_release.descriptor import (
    DESCRIPTOR_FILE,
    DESCRIPTOR_VERSION,
    MAX_DESCRIPTOR_BYTES,
    MAX_DESCRIPTION,
    MAX_PACKAGES,
    MAX_ARCHITECTURES,
    FORMAT_APT,
    FORMAT_RPM,
    FORMAT_MACOS_PKG,
    Apt,
    Rpm,
    MacosPkg,
    Descriptor,
    DescriptorError,
    check_descriptor,
)
