# Releases.Converge

`hostkeeper.operator.v1.Releases/Converge` · access: read-only · CLI: `hk releases converge` · gateway: `POST /hostkeeper.operator.v1.Releases/Converge`

How far a service's hosts are from its desired version. Changes nothing. Takes CI's OIDC
token or the operator token.

## Request: ConvergeRequest

| field | JSON name | type | no. | comment |
|---|---|---|---|---|
| `service` | `service` | string | 1 | _No comment in the proto._ |
| `host_group` | `hostGroup` | string | 2 | The host group. From a coordinator that holds host groups: empty for every group that lists the service and has a desired version of it, converged when all are. |

## Response: ConvergeResponse

| field | JSON name | type | no. | comment |
|---|---|---|---|---|
| `convergence` | `convergence` | [Convergence](../hostkeeper.operator.v1.md#convergence) | 1 | _No comment in the proto._ |
