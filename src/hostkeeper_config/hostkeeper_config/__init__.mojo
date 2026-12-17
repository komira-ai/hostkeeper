"""`hostkeeper_config`: the daemon config of a host and the rules a manifest shares, in Mojo (docs/design/mojo-hostkeeper.md,
step H3). The port of the Rust crate `hostkeeper-config`, module by module:

- `debug_text`: `debug_str` and `debug_char`, the spelling of Rust's `{:?}` of a string and of a character.
- `platform`: `Platform`, the closed set of platforms a package is built for, and `UnknownPlatform`.
- `serial_console`: `SerialConsole`, the serial port of the console baseline, and the two files that put it there.
- `hostkeeper_version`: `HostkeeperVersion`, `major.minor.patch`, and `BadHostkeeperVersion`.
- `names`: the grammars of service names, versions, paths, unit names and launchd labels.
- `manifest`: the manifest value, its refusals, and the rules a release shares with it (health URL, boot, drain and
  resume steps, refused prefixes).
- `ip`: `IpAddr`, an IPv4 or IPv6 address read and written as Rust's `std::net` does.
- `url`: the URL grammar of the config and the health URL (internal).
- `table`: reading a TOML document against the keys it may hold (internal).
- `daemon`: `DaemonConfig`, the host's `hostkeeper.toml`, read from its text by a strict loader.

The package reads no clock, opens no socket and reads no file: reading the config file itself (`trust.rs`,
`DaemonConfig::load`) comes with komira's trusted open (step K57).
"""

from hostkeeper_config.daemon import (
    Bounds,
    ConfigError,
    DaemonConfig,
    HttpsUrl,
    MIN_FETCH_BYTES_PER_SEC,
    Sha256Hex,
    TrustedSigners,
    ref_matches,
)
from hostkeeper_config.debug_text import debug_char, debug_str
from hostkeeper_config.hostkeeper_version import BadHostkeeperVersion, HostkeeperVersion
from hostkeeper_config.ip import IpAddr
from hostkeeper_config.manifest import (
    Class,
    DRAIN_STEP,
    Expected,
    FileEntry,
    HealthUrlError,
    Hook,
    MAX_BOOT_NAME,
    Manifest,
    ManifestRefusal,
    RESUME_STEP,
    Timeouts,
    check_health_url,
    is_boot_step,
    is_drain_step,
    is_resume_step,
    refused_prefixes,
    step_names,
)
from hostkeeper_config.names import (
    MAX_INSTANCE,
    MAX_NAME,
    MAX_PATH,
    MAX_UNIT_NAME,
    NameError,
    PLIST_SUFFIX,
    PathError,
    SERVICE_NAME_RULE,
    ServiceName,
    UnitError,
    UnitName,
    VERSION_RULE,
    Version,
    check_path,
    check_relative,
    is_service_name,
    is_version,
    is_within,
    launchd_label,
    plist_label,
    unit_suffixes,
)
from hostkeeper_config.platform import Platform, UnknownPlatform
from hostkeeper_config.serial_console import (
    GETTY_DROP_IN,
    GRUB_CONSOLE_FILE,
    NotASerialPort,
    SerialConsole,
)
