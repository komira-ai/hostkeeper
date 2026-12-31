# =============================================================================
# test_gateway_methods.mojo -- which paths are gateway methods: the unary methods of the 17 operator services (and the retired `Mdm`),
# and the table that says so equals the `rpc` lines of the protos.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/grpc/tests/gateway.rs, test by test (numbered in the order of gateway.rs):
#
#   10 gateway_pool_decodes_the_embedded_descriptors_only   -> test_gateway_pool_decodes_the_embedded_descriptors_only
#   11 gateway_finds_only_unary_methods_of_its_package      -> test_gateway_finds_only_unary_methods_of_its_package
#
# What differs from the Rust file, and why:
#
# - The Rust gateway finds a method in the descriptor pool embedded in `hostkeeper_proto`; Mojo has no descriptor pool, so `is_method`
#   is a static table. Test 10's "the pool decodes the embedded descriptors, and `[0xff]` is no pool" has no Mojo form; what it protects
#   (a path is a gateway path exactly when the proto says so) is `test_the_table_equals_the_rpc_lines_of_the_protos`, which reads the
#   proto files and so fails when a method is added to a proto and not to the table, or the other way (T15's negative case).
# - Test 11 builds a one-file pool with a client-streaming and a server-streaming method. The table has no such method (`Ssh.Tunnel`,
#   the one streaming rpc of the protos, is not in it), so the streaming rule is asserted on `Ssh/Tunnel` and the package rule on a path of
#   another package that has a service of the same name.
#
# New tests: the table equals the proto files, the shape of the table (index, path, no duplicate), the 18 services and the 15 retired
# `Mdm` methods are listed.
#
# Files read, staged from //crates/hostkeeper-proto:proto/hostkeeper/operator/v1/<name>.proto under proto/<name>.proto, for the 13 files
# that declare a service (accounts, console, enrollment, hardware, hostgroups, layout, maintenance, mdm, operator, repositories,
# rollouts, ssh, xcode).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.gateway_methods import is_method, method_at, method_count

comptime PACKAGE = "/hostkeeper.operator.v1."
"""The start of every gateway path."""

comptime EXCLUDE = "/hostkeeper.operator.v1.Hosts/Exclude"
comptime SET_DESIRED = "/hostkeeper.operator.v1.Releases/SetDesired"


def _found(path: String) -> Bool:
    return Bool(is_method(path))


def _proto_files() -> List[String]:
    """The proto files that declare a service of `hostkeeper.operator.v1`, by the name they are staged under."""
    var out = List[String]()
    out.append("accounts")
    out.append("console")
    out.append("enrollment")
    out.append("hardware")
    out.append("hostgroups")
    out.append("layout")
    out.append("maintenance")
    out.append("mdm")
    out.append("operator")
    out.append("repositories")
    out.append("rollouts")
    out.append("ssh")
    out.append("xcode")
    return out^


def _read(name: String) raises -> String:
    var text = String()
    with open(String("proto/", name, ".proto"), "r") as f:
        text = f.read()
    return text^


def _word_after(line: String, keyword: String, stop: String) -> String:
    """The text of `line` between `keyword` and the first `stop` after it, or the empty string when `line` has no `keyword`."""
    var at = line.find(keyword).or_else(-1)
    if at < 0:
        return String()
    var start = at + keyword.byte_length()
    var rest = String(line[byte = start : line.byte_length()])
    var end = rest.find(stop).or_else(-1)
    if end < 0:
        return String()
    return String(String(rest[byte=0:end]).strip())


def _unary_paths_of(text: String) -> List[String]:
    """The paths `/hostkeeper.operator.v1.<Service>/<Method>` of the unary `rpc` lines of a proto file, in the order of the file: a line
    `rpc Name(Request) returns (Response)` is unary, one with the word `stream` in it is not."""
    var out = List[String]()
    var service = String()
    for raw in text.split("\n"):
        var line = String(String(raw).strip())
        if line.startswith("service "):
            service = _word_after(line, "service ", " ")
        elif line.startswith("rpc "):
            if line.find("stream ").or_else(-1) >= 0:
                continue
            var name = _word_after(line, "rpc ", "(")
            out.append(String(PACKAGE, service, "/", name))
    return out^


def _all_proto_paths() raises -> List[String]:
    var out = List[String]()
    var files = _proto_files()
    for i in range(len(files)):
        var paths = _unary_paths_of(_read(files[i]))
        for j in range(len(paths)):
            out.append(paths[j].copy())
    return out^


# Catches: a gateway that serves a method the proto does not have, or refuses one it has (a new rpc added to a proto and not to the table).
def test_the_table_equals_the_rpc_lines_of_the_protos() raises:
    """Proves: the unary methods of the table are exactly the unary `rpc` lines of the 13 proto files that declare a service, no more and no fewer, each found by `is_method` at the index `method_at` gives it; `Ssh.Tunnel`, the one streaming rpc, is not among them."""
    var paths = _all_proto_paths()
    assert_true(len(paths) > 100, "the proto files were read")
    assert_equal(method_count(), len(paths))
    for i in range(len(paths)):
        var found = is_method(paths[i])
        assert_true(Bool(found), paths[i])
        assert_equal(method_at(found.value()).path, paths[i])
    for i in range(method_count()):
        var path = method_at(i).path.copy()
        var listed = False
        for j in range(len(paths)):
            if paths[j] == path:
                listed = True
        assert_true(listed, String(path, " is in the table and in no proto"))
    assert_false(_found("/hostkeeper.operator.v1.Ssh/Tunnel"))


# Catches: a table whose method knows another index than its position, a path that is not the service and the method, or one listed twice.
def test_every_method_of_the_table_knows_its_index_its_path_and_its_names() raises:
    """Proves: the method at index i has index i, the path `/hostkeeper.operator.v1.<service>/<name>` of its own names, and no path is listed twice; `is_method` of its path answers its index."""
    var count = method_count()
    assert_true(count > 100)
    for i in range(count):
        var method = method_at(i)
        assert_equal(method.index, i)
        assert_equal(method.path, String(PACKAGE, method.service, "/", method.name))
        assert_true(method.service != "" and method.name != "")
        var found = is_method(method.path)
        assert_true(Bool(found), method.path)
        assert_equal(found.value(), i, method.path)
    for i in range(count):
        for j in range(i + 1, count):
            assert_true(method_at(i).path != method_at(j).path, String(method_at(i).path, " is listed twice"))


# Catches: a service the table forgot (its methods answer 404 on the gateway), or one that is not an operator service.
def test_the_table_lists_the_operator_services_and_the_retired_mdm() raises:
    """Proves: the table names the 17 operator services and the retired `Mdm` (18 in all), with the methods of one of each kind of service, and the 15 methods of `Mdm` are listed so the router can answer them UNIMPLEMENTED."""
    var services = List[String]()
    var mdm = 0
    for i in range(method_count()):
        var service = method_at(i).service.copy()
        var seen = False
        for j in range(len(services)):
            if services[j] == service:
                seen = True
        if not seen:
            services.append(service^)
        if method_at(i).service == "Mdm":
            mdm += 1
    assert_equal(len(services), 18)
    assert_equal(mdm, 15)
    var want = List[String]()
    want.append("Alerts")
    want.append("ApiTokens")
    want.append("Audit")
    want.append("Console")
    want.append("Enrollment")
    want.append("Hardware")
    want.append("HostGroups")
    want.append("Hosts")
    want.append("Layout")
    want.append("Maintenance")
    want.append("Mdm")
    want.append("Releases")
    want.append("Repositories")
    want.append("Rollouts")
    want.append("Services")
    want.append("Ssh")
    want.append("Users")
    want.append("Xcode")
    for i in range(len(want)):
        var present = False
        for j in range(len(services)):
            if services[j] == want[i]:
                present = True
        assert_true(present, want[i])
    assert_true(_found("/hostkeeper.operator.v1.Mdm/ListDevices"))
    assert_true(_found("/hostkeeper.operator.v1.Mdm/ConfirmEnrollment"))
    assert_true(_found("/hostkeeper.operator.v1.Ssh/SignUserCert"))
    assert_true(_found("/hostkeeper.operator.v1.Hardware/Log"))


# Catches: a path that is a gateway path but does not name a method of the operator package (the agent's, the local admin's, a missing
# method or service, a path with a segment too many or too few, a missing leading slash).
def test_gateway_pool_decodes_the_embedded_descriptors_only() raises:
    """Proves: `is_method` finds `Hosts/Exclude`, `Releases/SetDesired` and `Audit/List` and their method rebuilds the path; it finds nothing for the agent's `Coordinator/Heartbeat`, the local `Admin/Status`, `Hosts/Nope`, `Nope/Exclude`, `Hosts/Exclude/extra`, a service with no method, a path with no leading slash, a path of another service package, and the empty string and `/`."""
    var paths = List[String]()
    paths.append(String(EXCLUDE))
    paths.append(String(SET_DESIRED))
    paths.append("/hostkeeper.operator.v1.Audit/List")
    for i in range(len(paths)):
        var found = is_method(paths[i])
        assert_true(Bool(found), paths[i])
        var method = method_at(found.value())
        assert_equal(String("/hostkeeper.operator.v1.", method.service, "/", method.name), paths[i])
    var none = List[String]()
    none.append("/hostkeeper.agent.v1.Coordinator/Heartbeat")
    none.append("/hostkeeper.local.v1.Admin/Status")
    none.append("/hostkeeper.operator.v1.Hosts/Nope")
    none.append("/hostkeeper.operator.v1.Nope/Exclude")
    none.append("/hostkeeper.operator.v1.Hosts/Exclude/extra")
    none.append("/hostkeeper.operator.v1.Hosts")
    none.append("/hostkeeper.operator.v1.Hosts/")
    none.append("hostkeeper.operator.v1.Hosts/Exclude")
    none.append("/hostkeeper.operator.v1.Hosts/exclude")
    none.append("/hostkeeper.operator.v1.Hosts/Exclude ")
    none.append("//hostkeeper.operator.v1.Hosts/Exclude")
    none.append("/nope.Service/Method")
    none.append("/index.html")
    none.append("/v1/anything-else")
    none.append("/")
    none.append("")
    for i in range(len(none)):
        assert_false(_found(none[i]), none[i])


# Catches: a gateway that serves a streaming method, a method of another package that shares a service name, or a path short of one of
# its two parts.
def test_gateway_finds_only_unary_methods_of_its_package() raises:
    """Proves: a path is a gateway path only when its package is `hostkeeper.operator.v1`, its service and its method both exist, and the method is unary: `Ssh/Tunnel` (streaming), the same service names in the agent and local packages, a missing method, a missing service, and a path with only a service or without its slash are not."""
    assert_true(_found(EXCLUDE))
    assert_true(_found("/hostkeeper.operator.v1.Ssh/HostKeys"))
    assert_false(_found("/hostkeeper.operator.v1.Ssh/Tunnel"))
    assert_false(_found("/hostkeeper.agent.v1.Hosts/Exclude"))
    assert_false(_found("/hostkeeper.local.v1.Hosts/Exclude"))
    assert_false(_found("/other.package.Hosts/Exclude"))
    assert_false(_found("/hostkeeper.operator.v1.Hosts/Missing"))
    assert_false(_found("/hostkeeper.operator.v1.Missing/Exclude"))
    assert_false(_found("/hostkeeper.operator.v1.Hosts"))
    assert_false(_found("hostkeeper.operator.v1.Hosts/Exclude"))
    assert_false(_found("/hostkeeper.operator.v2.Hosts/Exclude"))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
