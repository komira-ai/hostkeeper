"""`hostkeeper_wire`: what the update agent and the update coordinator say to each other, in Mojo
(docs/design/mojo-hostkeeper.md, section 2.3).

The port of the Rust crate `hostkeeper-wire` (step H2 of that page's section 6.2). Pure: it reads no clock and opens no
socket; the one file it reads is a secret, through komira's trusted open.

Modules:
  - names.mojo          : `RoleName`, `HostId`, `Platform` (`hostkeeper_wire::names`).
  - version.mojo        : `Version`, the one rule for a version string, its order and its commit; `host_order`,
                          the order a host's daemon compares versions by (`version`).
  - wire_report.mojo    : the optional facts of a heartbeat (`StepRun`, `StepDeferrals`, `DeferredReport`,
                          `LocalHalt`, `StepSecs`), the tokens and names they carry, the feature and service
                          names, and the cut of a text to its bound (`wire_report`, and the shared names of `wire`).
  - reply.mojo          : `Reply` and `ServiceReply`, the coordinator's answer as an older agent reads it (`wire`).
  - answer.mojo         : `Answer`, the reply with its gated fields (order terms, features, halts, acks), and
                          `VerdictAck` (`wire_report`).
  - wire.mojo           : `Heartbeat`, `ServiceBeat`, `UpdateResult`, `Agent`, `Health`, `Outcome` (`wire`).
  - heartbeat_read.mojo : `read_heartbeat`, the coordinator's read that drops a bad services list or a bad
                          optional fact and keeps the host (`wire`).
  - san.mojo            : the URIs, DNS names and IPs of a certificate's subjectAltNames (`san`).
  - identity.mojo       : the updater a certificate names, under two URI prefixes (`identity`).
  - secret.mojo         : a secret file read under the file rule (`secret`).
  - operator_keys.mojo  : the SSH public keys of the managed `authorized_keys` block, their rules and digest
                          (`operator_keys`).
  - prerequisites.mojo  : the host prerequisites a host group names, their rules and digest (`prerequisites`).

The JSON of every type is read as serde reads the Rust type and written as serde writes it, byte for byte.
`operator_keys` and `prerequisites` each have a `check_set` and a `digest`: import those from their module.

The public API takes and returns owned values only (`String`, `List`, `Optional`, `JsonValue`, the structs); no
pointers.
"""

from .names import (
    ROLE_MAX_LEN,
    HostId,
    HostIdError,
    Platform,
    RoleName,
    RoleNameError,
)
from .version import Version, VersionError, host_order
from .wire_report import (
    ORDER_FEATURE,
    VERDICT_ACKS_FEATURE,
    Class,
    CommitState,
    DeferredReport,
    LocalHalt,
    OrderId,
    PackageDigest,
    Phase,
    StepDeferrals,
    StepName,
    StepRun,
    StepSecs,
    Token,
)
from .reply import Reply, ServiceReply
from .answer import Answer, HaltGenerations, VerdictAck
from .wire import (
    Agent,
    AgentName,
    Health,
    Heartbeat,
    Outcome,
    ServiceBeat,
    UpdateResult,
)
from .heartbeat_read import HeartbeatRead, read_heartbeat
from .san import SanError, SanIp, SanNames, names_of, uri_values_of
from .identity import Identity, IdentityError, PrefixError, SanPrefixes, identity_of
from .secret import OpenToken, SecretError, open_token, read_secret, read_token
from .operator_keys import KeyLineError, KeySetError, public_key
from .prerequisites import Prerequisite, PrerequisiteSetError
