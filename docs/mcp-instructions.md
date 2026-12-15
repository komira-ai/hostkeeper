# Using hostkeeper's tools

These tools call hostkeeper's coordinator, which rolls each service's versions out to its hosts, through `hk`, the operator's
command line, with the operator's own settings file and token. Each tool is one method of the operator API, named
`<service>_<method>`; its arguments are that method's request as a JSON object, and they are checked against the tool's input
schema before anything runs.

- A read tool changes nothing. Start from one: `releases_converge` with `{"service":"web"}` says how far the hosts of the service
  `web` are from its desired version; `releases_status`, `hosts_list` and `alerts_list` tell the rest.
- A write tool changes the fleet, and is listed only when the server was started with `--allow-writes`. Before you call one, say
  what it will change and ask the operator.
- A result is the coordinator's answer as JSON, in `structuredContent`. A failed call is one fixed sentence with `hk`'s exit
  status: 1, the coordinator could not be reached or failed; 2, the request was wrong, so check the arguments against the input
  schema; 3, the operator may not make the call. Do not repeat a call that failed with the same arguments without saying why.
- A call that ran past its time limit, or was ended by a signal, may have taken effect: read the state before you call again.
- There is no tool to wait: to follow a rollout, call `releases_converge` again later.
- No tool reads or makes a secret. Creating API tokens or users, resetting a password and storing MDM secrets are done by a
  person with `hk` in a terminal.
