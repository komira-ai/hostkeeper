# =============================================================================
# trusted_publishers.mojo -- a GitHub Actions run that may set a package's desired version.
# =============================================================================
#
# The port of the data and the serde form of crates/hostkeeper-coordinator/src/trusted_publishers.rs: `TrustedPublisher`
# (repository, workflow file, ref, environment, repository id, called workflows and the host groups it is limited to;
# `deny_unknown_fields`, every field with a default). The ref is `ref` in JSON and `git_ref` in the struct. The Rust file
# runs no check when it reads: the store reads the JSON column of a package's list as it stands, and so does this port.
#
# Not ported, because the store does not call them: `DEFAULT_REF`, the matching of a verified token (`admits`,
# `broken`, `starts`, `same_run`), the import of an allow-list file, the proto conversion, and the operator calls
# `Services.ListTrustedPublishers`, `PutTrustedPublisher` and `RemoveTrustedPublisher` (service logic).
# =============================================================================

from json import JsonValue

from hostkeeper_coordinator_store._debug import debug_list, debug_str
from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    deny_unknown,
    field_names,
    json_strings,
    member,
    present,
    read_string_list,
    string_or,
    struct_object,
)


def _strings_or_empty(obj: JsonValue, key: String, strict: Bool) raises JsonError -> List[String]:
    """A `Vec<String>` field with a default: empty when absent."""
    var found = member(obj, key, strict)
    if found:
        return read_string_list(found.take())
    return List[String]()


struct TrustedPublisher(Copyable, Equatable, Movable, Writable):
    """One trusted publisher of a package. An empty field is not matched."""

    var repository: String
    """The token's `repository` claim: `owner/name`."""
    var workflow: String
    """The workflow file that started the run, from the root of the repository."""
    var git_ref: String
    """The token's `ref` claim (`ref` in JSON): `refs/heads/<branch>` or another full ref."""
    var environment: String
    """The token's `environment` claim; empty: the run's environment is not matched."""
    var repository_id: String
    """The token's `repository_id` claim, pinned by an imported entry."""
    var called_workflows: List[String]
    """The token's `job_workflow_ref`: one of these, when an imported entry pinned any."""
    var host_groups: Optional[List[String]]
    """The host groups a call of this entry may deploy to; none: any group that lists the package."""

    def __init__(out self):
        """The entry that names nothing: what `TrustedPublisher::default()` is."""
        self.repository = String()
        self.workflow = String()
        self.git_ref = String()
        self.environment = String()
        self.repository_id = String()
        self.called_workflows = List[String]()
        self.host_groups = Optional[List[String]]()

    def __init__(
        out self,
        var repository: String,
        var workflow: String,
        var git_ref: String,
        var environment: String,
        var repository_id: String,
        var called_workflows: List[String],
        var host_groups: Optional[List[String]],
    ):
        self.repository = repository^
        self.workflow = workflow^
        self.git_ref = git_ref^
        self.environment = environment^
        self.repository_id = repository_id^
        self.called_workflows = called_workflows^
        self.host_groups = host_groups^

    @staticmethod
    def from_json(value: JsonValue, strict: Bool = True) raises JsonError -> Self:
        """The entry `value` spells: every field optional, an unknown member refused."""
        var fields = String(
            "repository? workflow? ref? environment? repository_id? called_workflows? host_groups?"
        )
        var obj = struct_object(value, "struct TrustedPublisher", fields, strict)
        deny_unknown(obj, field_names(fields.replace("?", "")))
        var repository = string_or(obj, "repository", String(), strict)
        var workflow = string_or(obj, "workflow", String(), strict)
        var git_ref = string_or(obj, "ref", String(), strict)
        var environment = string_or(obj, "environment", String(), strict)
        var repository_id = string_or(obj, "repository_id", String(), strict)
        var called = _strings_or_empty(obj, "called_workflows", strict)
        var groups = Optional[List[String]]()
        var listed = present(obj, "host_groups", strict)
        if listed:
            groups = Optional[List[String]](read_string_list(listed.take()))
        return Self(repository^, workflow^, git_ref^, environment^, repository_id^, called^, groups^)

    def to_json(self) -> JsonValue:
        """The entry as serde writes it: `repository`, `workflow` and `ref` always, the rest left out when empty or none."""
        var w = ObjectWriter(False)
        w.put_string("repository", self.repository)
        w.put_string("workflow", self.workflow)
        w.put_string("ref", self.git_ref)
        if self.environment != "":
            w.put_string("environment", self.environment)
        if self.repository_id != "":
            w.put_string("repository_id", self.repository_id)
        w.put_unless_empty("called_workflows", json_strings(self.called_workflows))
        if self.host_groups:
            w.put("host_groups", json_strings(self.host_groups.value()))
        return w^.build()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.repository == other.repository
            and self.workflow == other.workflow
            and self.git_ref == other.git_ref
            and self.environment == other.environment
            and self.repository_id == other.repository_id
            and self.called_workflows == other.called_workflows
            and self.host_groups == other.host_groups
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "TrustedPublisher { repository: ", debug_str(self.repository), ", workflow: ", debug_str(self.workflow),
            ", git_ref: ", debug_str(self.git_ref), ", environment: ", debug_str(self.environment),
            ", repository_id: ", debug_str(self.repository_id), ", called_workflows: ",
            debug_list(self.called_workflows), " }",
        )
