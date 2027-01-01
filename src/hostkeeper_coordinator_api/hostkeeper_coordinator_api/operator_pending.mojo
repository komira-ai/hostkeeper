# =============================================================================
# operator_pending.mojo -- the methods of the operator API that this coordinator does not serve yet.
# =============================================================================
#
# The port of `PENDING` of crates/hostkeeper-coordinator/src/grpc/mod.rs: the gRPC path of every method of the operator API that no
# handler serves, each answered `UNIMPLEMENTED` with an empty message before any credential is read (`operator_admit.admit_via`).
#
# Differences from the Rust: the Rust list is empty (every method has its handler there). This one lists the 23 methods of the services
# that later steps port: Alerts, Maintenance, Xcode and Hardware (step H12), Ssh and Console (step H13). Those steps take their rows out
# of `_methods_of`. The retired `Mdm` service is not listed: it is no service this listener serves, and answers the same without a row.
# The table is here, and not in operator_table.mojo, so that the credential step and the dispatch both read it without importing
# each other.
# =============================================================================

comptime OPERATOR_PREFIX: StaticString = "/hostkeeper.operator.v1."
"""The start of the path of every method of the operator API."""


def _methods_of(service: String) -> List[String]:
    """The pending methods of `service`, in the order of their proto; none for a service this step serves."""
    var out = List[String]()
    if service == "Alerts":
        out.append(String("List"))
        out.append(String("Acknowledge"))
        out.append(String("Rebaseline"))
    elif service == "Maintenance":
        out.append(String("Schedule"))
        out.append(String("List"))
        out.append(String("Get"))
        out.append(String("Cancel"))
        out.append(String("RetryHost"))
        out.append(String("PutBack"))
    elif service == "Xcode":
        out.append(String("List"))
        out.append(String("Remove"))
    elif service == "Hardware":
        out.append(String("Log"))
    elif service == "Ssh":
        out.append(String("SignUserCert"))
        out.append(String("HostKeys"))
        out.append(String("PinHostKeys"))
        out.append(String("Revoke"))
        out.append(String("Tunnel"))
    elif service == "Console":
        out.append(String("Open"))
        out.append(String("Power"))
        out.append(String("SetBootDevice"))
        out.append(String("List"))
        out.append(String("Close"))
        out.append(String("Probe"))
    return out^


def pending_services() -> List[String]:
    """The services that have a pending method, in the order of `pending_paths`."""
    var out = List[String]()
    out.append(String("Alerts"))
    out.append(String("Maintenance"))
    out.append(String("Xcode"))
    out.append(String("Hardware"))
    out.append(String("Ssh"))
    out.append(String("Console"))
    return out^


def pending_paths() -> List[String]:
    """The path of every pending method."""
    var out = List[String]()
    var services = pending_services()
    for i in range(len(services)):
        var names = _methods_of(services[i])
        for j in range(len(names)):
            out.append(String(OPERATOR_PREFIX, services[i], "/", names[j]))
    return out^


def is_pending(path: String) -> Bool:
    """Whether `path` is the path of a pending method."""
    var prefix = String(OPERATOR_PREFIX)
    if not path.startswith(prefix):
        return False
    var rest = String(path[byte = prefix.byte_length() : path.byte_length()])
    var found = rest.find("/")
    if not found:
        return False
    var slash = found.value()
    var service = String(rest[byte=0:slash])
    var method = String(rest[byte = slash + 1 : rest.byte_length()])
    var names = _methods_of(service)
    for i in range(len(names)):
        if names[i] == method:
            return True
    return False
