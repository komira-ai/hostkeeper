# The HTTP/JSON gateway

> **Update 2026-11-14.** The `Mdm` service is no longer served: its methods answer `UNIMPLEMENTED`. The MDM was removed from the coordinator and the repository (`docs/design/coordinator-mdm.md`, superseded); Macs enroll through the bootstrap package (`docs/design/mac-bootstrap.md`). Where this document describes the MDM, its kit, its policy gate or the `mdm` package, it describes what was removed; the rest stands.

The coordinator's private listener serves the operator API twice: as gRPC, and as plain HTTP with
JSON bodies, the gateway. `hk` (which has no other transport) and the operator web app
([docs/ui-serving.md](ui-serving.md)) call the gateway. Both ways reach the same handlers with
the same checks; the gateway adds no rule of its own. How `hk` is organised is in
[docs/operator-cli.md](operator-cli.md); every request and response message is in the protos
(`crates/hostkeeper-proto/proto/hostkeeper/operator/v1`), from whose descriptor set the docs
site's build publishes the API reference at `/reference/api/`: a page per method, with its
request and response fields, its access and its command.

## Route

One route per unary method of the `hostkeeper.operator.v1` services (`Hosts`, `Releases`,
`Services`, `Enrollment`, `Audit`, `Alerts`, `Rollouts`, `Repositories`, `HostGroups`, `Users`,
`ApiTokens`, `Layout`, `Ssh`, `Console`, `Xcode`, `Maintenance`, `Hardware`):

```text
POST /<package>.<Service>/<Method>
```

for example `POST /hostkeeper.operator.v1.Releases/Converge`. A client sends `Content-Type: application/json` (the gateway reads the body as JSON whatever the header says); the response has
that type. Only the private listener (`--private-listen`)
serves the gateway; the heartbeat listener never does. The `Maintenance` service
(`maintenance.proto`) serves `Schedule`, `List`, `Get`, `Cancel`, `RetryHost` and `PutBack`.

The `Xcode` service (`List`, `Remove`) lists and removes the archives of the coordinator's Xcode
store. The archives themselves are not gateway calls: an operator's Mac uploads one with
`hk xcode add` (`hk xcode-push` is its second name for one release), which sends `PUT /v1/xcode/<sha256>?version=<version>&build=<build>` on the
private listener, with the operator's token as a bearer, and a host reads one with `GET /v1/xcode/<sha256>`, with byte
ranges, on the listener hosts use. Both answer only on a coordinator started with
`--xcode-dir`; without it the path is `not_found`.

## Authentication

The caller sends `Authorization: Bearer <token>`, as a gRPC call sends it in its `authorization`
metadata, and the token is checked before the body is read. A browser that has signed in
(`docs/operations/coordinator-state.md`, "The sign-in") sends its session cookie instead, with the
header `X-HK-CSRF` set to the session's CSRF token, an `Origin` that is the listener's own (when it
sends one), `Sec-Fetch-Site: same-origin` (when it sends one) and `Content-Type: application/json`;
the call is then made as the signed-in user, who is `by` in the audit as a token's name is (an API token's
call is made as its owner, with the token as the entry's `api_token`). A call
that fails one of those checks is `PERMISSION_DENIED` with the reason `csrf`, and one from a user
who must still choose a new password is `PERMISSION_DENIED` `password_change_required`; a cookie
that names no live session is no credential. A call with an `Authorization` header never has its
cookie read, and the gRPC path never reads one. A method may be declared session-only: a bearer is
refused it `PERMISSION_DENIED` `session_required`. None is now: the writes of the MDM setup were, and the `Mdm` service is no longer served (a call of it is `UNIMPLEMENTED`). `Users`, `ApiTokens`, `Layout`, `Ssh`, `Console`, `Xcode` and `Maintenance` take an operator only (a token
of the tokens file, a stored API token, or a session), and a bearer is resolved against the tokens file and the store's tokens
in one pass (`docs/operations/coordinator-state.md`, "Users and API tokens"). `Releases.SetDesired` takes CI's
OIDC token or an operator token; `Releases.Converge`, `Releases.WaitConverged` and
`Releases.GetRelease`, which change nothing, also take CI's OIDC token or an operator token. Each CI token is good once, and an operator token spends none. With CI's token `SetDesired` sets only the services
the admitting allow-list entry names. With an operator token it sets any service the coordinator
manages, and the set is one audit entry, `set_desired`, under the token's name (the service, and
as its reason the version, followed by `with package digest <digest>` when the call named one, or
`with release index <digest>` when it named a release index, the digest being the index's). A
set with `targets` is one audit entry `set_desired` whoever made it, CI's under `ci`: its reason
is the version, `with targets`, CI's workflow (`by workflow <job_workflow_ref>`) and the release
index (`and release index <digest>`) when there are, then for each platform its entries in
order, each as its installer, its artifact's digest and `manifest <SHA-256 of the manifest's encoding>` (docs/design/packages.md, section 3.4). A `SetDesired` whose targets hold a repository
entry is refused `repository_unknown` (`FAILED_PRECONDITION`, HTTP 400) when the registry
(`Repositories`) does not hold the repository the service names, or the entry's `repository` is not
`<name>-<suite>` of that repository's name and one of its suites. `Repositories` takes an operator
token only; `Put` and `Remove` are audited as `repository_put` and `repository_remove`, with the
operator's reason and then the repository's name, URI, suites and fingerprints, and for a private
repository (`access` `hosts`) `access hosts credential <path>`, the credential file's path, never
its bytes (for `Remove`, its name). `Put` of a private repository whose credential file the
coordinator cannot use is refused `credential_unusable` (`FAILED_PRECONDITION`, HTTP 400).
The JSON routes `POST /v1/desired` and `GET /v1/convergence` stay CI's only. The body of
`POST /v1/desired` takes a release index as `release_index` (its text) and
`release_index_digest`, and a refused index is a 400 with the reason `index_digest_mismatch` or
`index_invalid`. Every other method,
each of the other `Releases` methods among them, takes an operator token only. TLS authenticates the server only; there is no client certificate, and a bearer call reads and sets no cookie.

## Request and response

Both are the method's message in the canonical proto3 JSON mapping:

- field names are lowerCamelCase (`nodeId`, `maxUpdating`);
- 64-bit integers are strings (`"sinceSeq": "12"`);
- enums are their names (`"HEALTH_HEALTHY"`);
- bytes are base64;
- a field with its default value may be left out of a response, and a request.

A request body is one JSON document with nothing after it, of at most 256 KiB for
`Releases.SetDesired` and `Repositories.Put` (a repository's keyring is up to 64 KiB, 87,382
characters of base64), 64 KiB for `HostGroups.Put` and 4 KiB for every other method. In the `targets` object of a
`SetDesired`, a platform whose value is `null` is dropped before the body is read, so
`"linux-arm64": null` means the same as the key left out; a `targets` object that then names no
platform is refused as `INVALID_ARGUMENT` with the reason `target_invalid`. A field the message
does not have, a value of the wrong type, malformed JSON, a body that is too large and a body
that does not arrive whole are all refused as `INVALID_ARGUMENT` with the reason
`invalid_request`. A response is 200 with the response message.

A field the message does not have is what a coordinator older than its client refuses: the
client sends a field a later release added. So `hk`, on an `invalid_request`, asks the
coordinator's version (below) and says `coordinator_older` when the coordinator is older than
its own release ([docs/operator-cli.md](operator-cli.md)).

## The coordinator's version

`GET /v1/version` on the private listener, outside the gateway, takes no token and says which
release the coordinator is: `200` and `{"version":"X.Y.Z","commit":"<12 hex>"}`, the two halves
of what `hostkeeper-coordinator --version` prints as `X.Y.Z+<commit>`. With the query
`at_least=<version>` it is that answer when the coordinator is at least that version (by its
leading numbers: a build suffix does not order), and `409` with
`{"error":"coordinator_older","version":"...","commit":"..."}` when it is older; any other query
is `400` `{"error":"bad_request"}`. A coordinator from before the route answers `404`
`{"error":"not_found"}`, which says as much: it is older than the release that added it. A
release's deploy waits on `at_least=<the release>` before it sets the hosts
([github-actions.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/github-actions.md)), and the coordinator's machine updates the
coordinator ([coordinator-update.md](https://github.com/komira-ai/hostkeeper/blob/main/docs/deploy/coordinator-update.md)).

The gateway answers every call as soon as its handler does, and adds no deadline once the body
is read. One method is held: `Releases.WaitConverged` answers when the service's hosts have
converged on the version, the service is halted, another version is desired, or its `waitSecs`
(1 to 1800) have passed, so a client's own timeout must be longer than `waitSecs`. A
coordinator holds at most 16 such calls at once; the next is refused `FAILED_PRECONDITION` with
the reason `too_many_waits`, and a `waitSecs` of 0 or above 1800 is `INVALID_ARGUMENT`
`invalid_wait`. A held call sends no byte until it is answered, so a client on a path that drops
a silent connection holds short calls and asks again (`hk releases wait` holds 60 seconds at
most). An answer that is not `CONVERGED` carries `notYet` (waits.proto): each host the wait reads
that is not settled on the version, its state and since when the coordinator knows, and why each
update plan waits.

## Errors

Any other answer of a gateway call is a JSON body with two strings:

```json
{"code": "FAILED_PRECONDITION", "reason": "below_min_version"}
```

`code` is the name of the gRPC status code and `reason` is the status's message: the lowercase
token of the service's refusal enum (`HostsRefusal`, `ReleasesRefusal`, and so on), the same as a
gRPC call's message. The HTTP status follows the code:

<!-- status-table -->
| Code | HTTP status |
|---|---|
| `OK` | 200 |
| `CANCELLED` | 499 |
| `UNKNOWN` | 500 |
| `INVALID_ARGUMENT` | 400 |
| `DEADLINE_EXCEEDED` | 504 |
| `NOT_FOUND` | 404 |
| `ALREADY_EXISTS` | 409 |
| `PERMISSION_DENIED` | 403 |
| `RESOURCE_EXHAUSTED` | 429 |
| `FAILED_PRECONDITION` | 400 |
| `ABORTED` | 409 |
| `OUT_OF_RANGE` | 400 |
| `UNIMPLEMENTED` | 501 |
| `INTERNAL` | 500 |
| `UNAVAILABLE` | 503 |
| `DATA_LOSS` | 500 |
| `UNAUTHENTICATED` | 401 |
<!-- /status-table -->

Only the HTTP status 200 is a success.

## What is never served

- No other route. A path that is not a method of `hostkeeper.operator.v1` is not a gateway path:
  the methods of `hostkeeper.agent.v1` and `hostkeeper.local.v1` answer 404, and so does any
  other path the private listener does not serve.
- Only `POST`. Any other method on a gateway path, `OPTIONS` and `GET` included, answers 405.
- No CORS: no answer carries an `Access-Control-*` header, so a page from another origin cannot
  call the gateway.
- No gRPC-web, no streaming and no reflection. A gRPC call is HTTP/2 with `Content-Type: application/grpc` and does not go through the gateway.
  The UI's Remote SSH terminal (`GET /v1/ssh/terminal`, a WebSocket) is a route of its own on the
  private listener, not a gateway call: see `docs/operations/ssh-ca.md`.
