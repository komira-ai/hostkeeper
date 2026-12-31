# =============================================================================
# claims.mojo -- what a host said about itself when it asked to join.
# =============================================================================
#
# The port of `Claims` of crates/hostkeeper-enrollment/src/enroll/mod.rs, the part the inventory reads: what an operator
# recognises a machine by. Claims authorise nothing; the inventory compares them with its records. The enrollment store is
# step H10's, so the groups package holds the claims as plain data (the `claims` field of `EnrolledHost` in seams.mojo) and the two readers
# the matches use (`data_macs`, `bmc`).
#
# Differences from the Rust: a MAC address is its one spelling as text (`aa:bb:cc:dd:ee:ff`, lower case), where the Rust holds
# a `MacAddress`; two spellings of one address read as one text, and the texts sort as the octets do.
# =============================================================================

from hostkeeper_enrollment.names import MacAddress


def sorted_unique(var texts: List[String]) -> List[String]:
    """`texts` in the order of their bytes, each once."""
    for i in range(1, len(texts)):
        var held = texts[i].copy()
        var j = i
        while j > 0 and texts[j - 1] > held:
            texts[j] = texts[j - 1].copy()
            j -= 1
        texts[j] = held^
    var out = List[String]()
    for i in range(len(texts)):
        if i == 0 or texts[i] != texts[i - 1]:
            out.append(texts[i].copy())
    return out^


def mac_text(text: String) -> Optional[String]:
    """`text` as a MAC address in its one spelling, none when it reads as none."""
    try:
        return Optional[String](String(MacAddress.parse(text)))
    except _:
        return Optional[String]()


def is_universal_unicast(mac: String) -> Bool:
    """Whether the MAC `mac` (in its one spelling) was assigned by the maker of the interface: a made-up address (a bridge's, a
    virtual machine's) may repeat on another host, so it binds no host."""
    try:
        return MacAddress.parse(mac).is_universal_unicast()
    except _:
        return False


struct Claims(Copyable, Equatable, Movable, Writable):
    """What a host says about itself when it asks to join."""

    var machine_id: String
    var dmi_serial: String
    var dmi_product_uuid: String
    var addresses: List[String]
    """The addresses of its interfaces, as it spelled them."""
    var mac_serial: String
    """A Mac's serial number."""
    var mac_platform_uuid: String
    """A Mac's platform UUID."""
    var bmc_mac: String
    """The MAC address of the host's BMC; empty when the host claimed none."""

    def __init__(out self):
        """No claim."""
        self.machine_id = String()
        self.dmi_serial = String()
        self.dmi_product_uuid = String()
        self.addresses = List[String]()
        self.mac_serial = String()
        self.mac_platform_uuid = String()
        self.bmc_mac = String()

    def __init__(out self, var addresses: List[String], bmc_mac: String, mac_serial: String = String()):
        """The claims of a host that says its interface addresses, its BMC MAC (empty for none) and, for a Mac, its serial."""
        self.machine_id = String()
        self.dmi_serial = String()
        self.dmi_product_uuid = String()
        self.addresses = addresses^
        self.mac_serial = mac_serial.copy()
        self.mac_platform_uuid = String()
        self.bmc_mac = bmc_mac.copy()

    def data_macs(self) -> List[String]:
        """The claimed addresses that read as MAC addresses, in their one spelling, sorted, without duplicates. An address of
        another shape (an InfiniBand address) is left out."""
        var macs = List[String]()
        for i in range(len(self.addresses)):
            var mac = mac_text(self.addresses[i])
            if mac:
                macs.append(mac.take())
        return sorted_unique(macs^)

    def bmc(self) -> Optional[String]:
        """The claimed BMC MAC, when there is one that reads as a MAC address."""
        return mac_text(self.bmc_mac)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.machine_id == other.machine_id
            and self.dmi_serial == other.dmi_serial
            and self.dmi_product_uuid == other.dmi_product_uuid
            and self.addresses == other.addresses
            and self.mac_serial == other.mac_serial
            and self.mac_platform_uuid == other.mac_platform_uuid
            and self.bmc_mac == other.bmc_mac
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Claims { addresses: ", len(self.addresses), ", bmc_mac: ", self.bmc_mac, ", mac_serial: ", self.mac_serial, " }")
