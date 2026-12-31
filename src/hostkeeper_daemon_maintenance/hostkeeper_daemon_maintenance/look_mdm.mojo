# =============================================================================
# look_mdm.mojo -- the collector `mdm` of the maintenance look: the device-management settings of a Mac that must not be set.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_mdm.rs. Each setting is reported by name in `MacUpdateFacts.mdm_conflicts`:
# a profile or a declaration that defers, enforces or turns on software updates stands in the way of the updates hostkeeper runs.
# The collector reads four sources, in this order, and reports each name once (at most `MAX_MDM_CONFLICTS`, 16):
#
#   1. `DDM_STATE`, the software-update declarations the Mac holds. Apple does not document the file; its keys are as published
#      write-ups show them on macOS 26, and every key of this source is to be shown on a Mac by the Mac proof.
#      - `com.apple.configuration.softwareupdate.enforcement.specific`: a dictionary anywhere in the file (through dictionaries and
#        arrays) holds `TargetOSVersion` or `TargetBuildVersion`, an enforced update's target;
#      - in the dictionary at `SUCorePersistedStatePolicyFields` then `SUCoreDDMDeclarationGlobalSettings` (the
#        `softwareupdate.settings` declaration): a key whose name contains `deferral` (ASCII case-insensitive) that is on is reported
#        as `Deferrals`; `automaticallyInstallOSUpdates` or `automaticallyInstallSystemAndSecurityUpdates` on is reported as
#        `AutomaticActions`; a key whose name contains `beta` (ASCII case-insensitive) that is on is reported as `Beta`.
#   2. `MANAGED_PREFERENCES`/com.apple.applicationaccess.plist (the restrictions payload): `forceDelayedSoftwareUpdates`,
#      `forceDelayedMajorSoftwareUpdates`, `forceDelayedAppSoftwareUpdates`, `enforcedSoftwareUpdateDelay`,
#      `enforcedSoftwareUpdateMajorOSDeferredInstallDelay`, `enforcedSoftwareUpdateMinorOSDeferredInstallDelay` and
#      `enforcedSoftwareUpdateNonOSDeferredInstallDelay`, each by its own name when on.
#   3. `MANAGED_PREFERENCES`/com.apple.SoftwareUpdate.plist: `CatalogURL`, `AllowPreReleaseInstallation`,
#      `AutomaticallyInstallMacOSUpdates` and `restrict-software-update-require-admin-to-install`, each by its own name when on.
#   4. `APP_STORE_XCODE` when an Xcode in `/Applications` holds `Contents/_MASReceipt/receipt`: the App Store installed it and
#      would update it in place.
#
# A key is on by one rule (`look_plist.is_on`). Only the device's own files at the top of `MANAGED_PREFERENCES` are read, not the
# per-user subdirectories. A file that is not there adds nothing; one that is there and cannot be read is the error of the port, so
# an unreadable file is reported unreadable and never as a clean Mac. The section always has the Mac's facts.
#
# Deviations from the Rust:
#   * The collector is generic over its `Plists` (`MdmConflicts[P]`), not a `Box<dyn Plists>`; `mdm_at_host` is `at_host`.
#   * `reported()` is a `List[String]`; the constants of the keys are public, which the tests read.
#
# Not ported: nothing of the file.
# =============================================================================

from plist import PlistKind, PlistValue

from hostkeeper_daemon_maintenance.collect import APPLICATIONS, Collector, Look, Section, xcode_apps
from hostkeeper_daemon_maintenance.collect_proto import new_mac
from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.look_plist import HostPlists, Plists, dict_get, element_of, is_on, keys_of
from hostkeeper_proto.agent_maintenance import MacUpdateFacts

comptime MANAGED_PREFERENCES = "/Library/Managed Preferences"
"""The directory of the device's managed preferences."""
comptime DDM_STATE = "/var/db/softwareupdate/SoftwareUpdateDDMStatePersistence.plist"
"""The software-update declarations' state, which Apple does not document."""
comptime APP_STORE_XCODE = "xcode-app-store"
"""The conflict named when the App Store installed an Xcode."""

comptime ENFORCED = "com.apple.configuration.softwareupdate.enforcement.specific"
comptime POLICY_FIELDS = "SUCorePersistedStatePolicyFields"
comptime GLOBAL_SETTINGS = "SUCoreDDMDeclarationGlobalSettings"
comptime DEFERRALS = "Deferrals"
comptime AUTOMATIC_ACTIONS = "AutomaticActions"
comptime BETA = "Beta"
comptime RESTRICTIONS = "com.apple.applicationaccess.plist"
comptime SOFTWARE_UPDATE = "com.apple.SoftwareUpdate.plist"


def _targets() -> List[String]:
    return [String("TargetOSVersion"), String("TargetBuildVersion")]


def _automatic_keys() -> List[String]:
    return [String("automaticallyInstallOSUpdates"), String("automaticallyInstallSystemAndSecurityUpdates")]


def _restriction_keys() -> List[String]:
    return [
        String("forceDelayedSoftwareUpdates"),
        String("forceDelayedMajorSoftwareUpdates"),
        String("forceDelayedAppSoftwareUpdates"),
        String("enforcedSoftwareUpdateDelay"),
        String("enforcedSoftwareUpdateMajorOSDeferredInstallDelay"),
        String("enforcedSoftwareUpdateMinorOSDeferredInstallDelay"),
        String("enforcedSoftwareUpdateNonOSDeferredInstallDelay"),
    ]


def _software_update_keys() -> List[String]:
    return [
        String("CatalogURL"),
        String("AllowPreReleaseInstallation"),
        String("AutomaticallyInstallMacOSUpdates"),
        String("restrict-software-update-require-admin-to-install"),
    ]


def _lower(text: String) -> String:
    """`text` with its ASCII capitals made small."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= UInt8(ord("A")) and b <= UInt8(ord("Z")):
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=Span(out))


def _named_on(settings: PlistValue, part: String) -> Bool:
    """Whether `settings` holds a key whose name contains `part` (ASCII case-insensitive) that is on."""
    var keys = keys_of(settings)
    for i in range(len(keys)):
        if part in _lower(keys[i]):
            var value = dict_get(settings, keys[i])
            if value and is_on(value.value()):
                return True
    return False


def _holds_target(dictionary: PlistValue) -> Bool:
    """Whether `dictionary`, or a dictionary anywhere inside it, holds an enforced update's target."""
    var targets = _targets()
    for i in range(len(targets)):
        if dictionary.has(targets[i]):
            return True
    var keys = keys_of(dictionary)
    for i in range(len(keys)):
        var value = dict_get(dictionary, keys[i])
        if value and _value_holds_target(value.value()):
            return True
    return False


def _value_holds_target(value: PlistValue) -> Bool:
    """`_holds_target` for a value: through dictionaries and arrays."""
    var kind = value.kind()
    if kind == PlistKind.DICTIONARY:
        return _holds_target(value)
    if kind == PlistKind.ARRAY:
        for i in range(len(value)):
            var element = element_of(value, i)
            if element and _value_holds_target(element.value()):
                return True
    return False


def _dictionary_at(parent: PlistValue, key: String) -> Optional[PlistValue]:
    """The dictionary `parent` holds at `key`, or none when it holds none."""
    var found = dict_get(parent, key)
    if found and found.value().kind() == PlistKind.DICTIONARY:
        return found^
    return None


def _declarations(state: PlistValue) -> List[String]:
    """The names of the software-update declarations' conflicts in the state file `state`."""
    var found = List[String]()
    if _holds_target(state):
        found.append(String(ENFORCED))
    var fields = _dictionary_at(state, POLICY_FIELDS)
    if not fields:
        return found^
    var settings = _dictionary_at(fields.value(), GLOBAL_SETTINGS)
    if not settings:
        return found^
    if _named_on(settings.value(), "deferral"):
        found.append(String(DEFERRALS))
    var automatic = _automatic_keys()
    for i in range(len(automatic)):
        var value = dict_get(settings.value(), automatic[i])
        if value and is_on(value.value()):
            found.append(String(AUTOMATIC_ACTIONS))
            break
    if _named_on(settings.value(), "beta"):
        found.append(String(BETA))
    return found^


struct MdmConflicts[P: Plists](Collector, Copyable, Movable):
    """The collector of the device-management settings that conflict with a run."""

    var plists: Self.P
    var root: HostRoot

    def __init__(out self, var plists: Self.P, var root: HostRoot):
        """The collector reading property lists through `plists` and the Xcodes' files under `root`."""
        self.plists = plists^
        self.root = root^

    def _managed(self, file: String, keys: List[String]) raises String -> List[String]:
        """The names in the managed-preferences file `file` among `keys` that are on, in the order of `keys`; none when there is
        no such file."""
        var found = List[String]()
        var dictionary = self.plists.dictionary(String(MANAGED_PREFERENCES) + "/" + file)
        if not dictionary:
            return found^
        for i in range(len(keys)):
            var value = dict_get(dictionary.value(), keys[i])
            if value and is_on(value.value()):
                found.append(keys[i].copy())
        return found^

    def name(self) -> String:
        return "mdm"

    def collect(self, look: Look) raises String -> Section:
        var found = List[String]()
        var state = self.plists.dictionary(DDM_STATE)
        if state:
            found.extend(_declarations(state.value()))
        found.extend(self._managed(RESTRICTIONS, _restriction_keys()))
        found.extend(self._managed(SOFTWARE_UPDATE, _software_update_keys()))
        var from_app_store = False
        var apps = xcode_apps(self.root)
        for i in range(len(apps)):
            if self.root.exists(String(APPLICATIONS) + "/" + apps[i] + "/Contents/_MASReceipt/receipt"):
                from_app_store = True
                break
        if from_app_store:
            found.append(String(APP_STORE_XCODE))
        var facts = new_mac()
        facts.mdm_conflicts = found^
        var section = Section.empty()
        section.mac = Optional[MacUpdateFacts](facts^)
        return section^


def mdm_at_host() -> MdmConflicts[HostPlists]:
    """The collector over the host's own files."""
    return MdmConflicts[HostPlists](HostPlists(HostRoot.host()), HostRoot.host())


def reported() -> List[String]:
    """Every name the collector can report, in the order a Mac with all of them set reports them: the declarations', the
    restrictions', `com.apple.SoftwareUpdate`'s, then `APP_STORE_XCODE`."""
    var names = List[String]()
    names.append(String(ENFORCED))
    names.append(String(DEFERRALS))
    names.append(String(AUTOMATIC_ACTIONS))
    names.append(String(BETA))
    names.extend(_restriction_keys())
    names.extend(_software_update_keys())
    names.append(String(APP_STORE_XCODE))
    return names^
