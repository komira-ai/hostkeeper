// Generated from hostkeeper-proto's descriptors by hostkeeper-ui-tests (`client_gen`). Do not
// edit: `cargo test -p hostkeeper-ui-tests --test client` fails when this file differs from what
// the descriptors make, and writes the current text beside its test binary.
//
// `createClient(call)` returns one object per service of the operator API, each with one
// function per method: `releases.setDesired(request)` is
// `call("hostkeeper.operator.v1.Releases/SetDesired", request)`, and returns what `call`
// returns. `ui/api.js` gives it the `call` that sends the request. The types of every
// request and reply are in `client.d.ts`.

export function createClient(call) {
  return Object.freeze({
    alerts: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Alerts/List", request),
      acknowledge: (request) => call("hostkeeper.operator.v1.Alerts/Acknowledge", request),
      rebaseline: (request) => call("hostkeeper.operator.v1.Alerts/Rebaseline", request),
    }),
    apiTokens: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.ApiTokens/List", request),
      create: (request) => call("hostkeeper.operator.v1.ApiTokens/Create", request),
      revoke: (request) => call("hostkeeper.operator.v1.ApiTokens/Revoke", request),
    }),
    audit: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Audit/List", request),
    }),
    console: Object.freeze({
      open: (request) => call("hostkeeper.operator.v1.Console/Open", request),
      power: (request) => call("hostkeeper.operator.v1.Console/Power", request),
      setBootDevice: (request) => call("hostkeeper.operator.v1.Console/SetBootDevice", request),
      list: (request) => call("hostkeeper.operator.v1.Console/List", request),
      close: (request) => call("hostkeeper.operator.v1.Console/Close", request),
      probe: (request) => call("hostkeeper.operator.v1.Console/Probe", request),
    }),
    enrollment: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Enrollment/List", request),
      approve: (request) => call("hostkeeper.operator.v1.Enrollment/Approve", request),
      reject: (request) => call("hostkeeper.operator.v1.Enrollment/Reject", request),
      addRecord: (request) => call("hostkeeper.operator.v1.Enrollment/AddRecord", request),
      listRecords: (request) => call("hostkeeper.operator.v1.Enrollment/ListRecords", request),
      removeRecord: (request) => call("hostkeeper.operator.v1.Enrollment/RemoveRecord", request),
      updateRecord: (request) => call("hostkeeper.operator.v1.Enrollment/UpdateRecord", request),
      openRecord: (request) => call("hostkeeper.operator.v1.Enrollment/OpenRecord", request),
    }),
    hardware: Object.freeze({
      log: (request) => call("hostkeeper.operator.v1.Hardware/Log", request),
    }),
    hostGroups: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.HostGroups/List", request),
      get: (request) => call("hostkeeper.operator.v1.HostGroups/Get", request),
      put: (request) => call("hostkeeper.operator.v1.HostGroups/Put", request),
      remove: (request) => call("hostkeeper.operator.v1.HostGroups/Remove", request),
      move: (request) => call("hostkeeper.operator.v1.HostGroups/Move", request),
    }),
    hosts: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Hosts/List", request),
      get: (request) => call("hostkeeper.operator.v1.Hosts/Get", request),
      exclude: (request) => call("hostkeeper.operator.v1.Hosts/Exclude", request),
      include: (request) => call("hostkeeper.operator.v1.Hosts/Include", request),
      setLabels: (request) => call("hostkeeper.operator.v1.Hosts/SetLabels", request),
      abort: (request) => call("hostkeeper.operator.v1.Hosts/Abort", request),
      retire: (request) => call("hostkeeper.operator.v1.Hosts/Retire", request),
      clearRecord: (request) => call("hostkeeper.operator.v1.Hosts/ClearRecord", request),
      retry: (request) => call("hostkeeper.operator.v1.Hosts/Retry", request),
    }),
    layout: Object.freeze({
      get: (request) => call("hostkeeper.operator.v1.Layout/Get", request),
      putName: (request) => call("hostkeeper.operator.v1.Layout/PutName", request),
      addRow: (request) => call("hostkeeper.operator.v1.Layout/AddRow", request),
      removeRow: (request) => call("hostkeeper.operator.v1.Layout/RemoveRow", request),
      putRack: (request) => call("hostkeeper.operator.v1.Layout/PutRack", request),
      removeRack: (request) => call("hostkeeper.operator.v1.Layout/RemoveRack", request),
      place: (request) => call("hostkeeper.operator.v1.Layout/Place", request),
      unplace: (request) => call("hostkeeper.operator.v1.Layout/Unplace", request),
      putDevice: (request) => call("hostkeeper.operator.v1.Layout/PutDevice", request),
      removeDevice: (request) => call("hostkeeper.operator.v1.Layout/RemoveDevice", request),
      putSled: (request) => call("hostkeeper.operator.v1.Layout/PutSled", request),
      removeSled: (request) => call("hostkeeper.operator.v1.Layout/RemoveSled", request),
    }),
    maintenance: Object.freeze({
      schedule: (request) => call("hostkeeper.operator.v1.Maintenance/Schedule", request),
      list: (request) => call("hostkeeper.operator.v1.Maintenance/List", request),
      get: (request) => call("hostkeeper.operator.v1.Maintenance/Get", request),
      cancel: (request) => call("hostkeeper.operator.v1.Maintenance/Cancel", request),
      retryHost: (request) => call("hostkeeper.operator.v1.Maintenance/RetryHost", request),
      putBack: (request) => call("hostkeeper.operator.v1.Maintenance/PutBack", request),
    }),
    mdm: Object.freeze({
      listDevices: (request) => call("hostkeeper.operator.v1.Mdm/ListDevices", request),
      putSecret: (request) => call("hostkeeper.operator.v1.Mdm/PutSecret", request),
      putSetting: (request) => call("hostkeeper.operator.v1.Mdm/PutSetting", request),
      listSecrets: (request) => call("hostkeeper.operator.v1.Mdm/ListSecrets", request),
      listSettings: (request) => call("hostkeeper.operator.v1.Mdm/ListSettings", request),
      createPushRequest: (request) => call("hostkeeper.operator.v1.Mdm/CreatePushRequest", request),
      putPushReply: (request) => call("hostkeeper.operator.v1.Mdm/PutPushReply", request),
      putPushCertificate: (request) => call("hostkeeper.operator.v1.Mdm/PutPushCertificate", request),
      status: (request) => call("hostkeeper.operator.v1.Mdm/Status", request),
      putName: (request) => call("hostkeeper.operator.v1.Mdm/PutName", request),
      verify: (request) => call("hostkeeper.operator.v1.Mdm/Verify", request),
      putAbmToken: (request) => call("hostkeeper.operator.v1.Mdm/PutAbmToken", request),
      getAbmPublicKey: (request) => call("hostkeeper.operator.v1.Mdm/GetAbmPublicKey", request),
      listEnrollmentRequests: (request) => call("hostkeeper.operator.v1.Mdm/ListEnrollmentRequests", request),
      confirmEnrollment: (request) => call("hostkeeper.operator.v1.Mdm/ConfirmEnrollment", request),
    }),
    releases: Object.freeze({
      setDesired: (request) => call("hostkeeper.operator.v1.Releases/SetDesired", request),
      converge: (request) => call("hostkeeper.operator.v1.Releases/Converge", request),
      force: (request) => call("hostkeeper.operator.v1.Releases/Force", request),
      unmarkBad: (request) => call("hostkeeper.operator.v1.Releases/UnmarkBad", request),
      clearHalt: (request) => call("hostkeeper.operator.v1.Releases/ClearHalt", request),
      status: (request) => call("hostkeeper.operator.v1.Releases/Status", request),
      markBad: (request) => call("hostkeeper.operator.v1.Releases/MarkBad", request),
      halt: (request) => call("hostkeeper.operator.v1.Releases/Halt", request),
      waitConverged: (request) => call("hostkeeper.operator.v1.Releases/WaitConverged", request),
      getRelease: (request) => call("hostkeeper.operator.v1.Releases/GetRelease", request),
    }),
    repositories: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Repositories/List", request),
      get: (request) => call("hostkeeper.operator.v1.Repositories/Get", request),
      put: (request) => call("hostkeeper.operator.v1.Repositories/Put", request),
      remove: (request) => call("hostkeeper.operator.v1.Repositories/Remove", request),
      discover: (request) => call("hostkeeper.operator.v1.Repositories/Discover", request),
      add: (request) => call("hostkeeper.operator.v1.Repositories/Add", request),
    }),
    rollouts: Object.freeze({
      advance: (request) => call("hostkeeper.operator.v1.Rollouts/Advance", request),
      pause: (request) => call("hostkeeper.operator.v1.Rollouts/Pause", request),
      resume: (request) => call("hostkeeper.operator.v1.Rollouts/Resume", request),
    }),
    services: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Services/List", request),
      assign: (request) => call("hostkeeper.operator.v1.Services/Assign", request),
      unassign: (request) => call("hostkeeper.operator.v1.Services/Unassign", request),
      setMinVersion: (request) => call("hostkeeper.operator.v1.Services/SetMinVersion", request),
      setRepository: (request) => call("hostkeeper.operator.v1.Services/SetRepository", request),
      put: (request) => call("hostkeeper.operator.v1.Services/Put", request),
      remove: (request) => call("hostkeeper.operator.v1.Services/Remove", request),
      listTrustedPublishers: (request) => call("hostkeeper.operator.v1.Services/ListTrustedPublishers", request),
      putTrustedPublisher: (request) => call("hostkeeper.operator.v1.Services/PutTrustedPublisher", request),
      removeTrustedPublisher: (request) => call("hostkeeper.operator.v1.Services/RemoveTrustedPublisher", request),
      hold: (request) => call("hostkeeper.operator.v1.Services/Hold", request),
      unhold: (request) => call("hostkeeper.operator.v1.Services/Unhold", request),
    }),
    ssh: Object.freeze({
      signUserCert: (request) => call("hostkeeper.operator.v1.Ssh/SignUserCert", request),
      hostKeys: (request) => call("hostkeeper.operator.v1.Ssh/HostKeys", request),
      pinHostKeys: (request) => call("hostkeeper.operator.v1.Ssh/PinHostKeys", request),
      revoke: (request) => call("hostkeeper.operator.v1.Ssh/Revoke", request),
    }),
    users: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Users/List", request),
      create: (request) => call("hostkeeper.operator.v1.Users/Create", request),
      disable: (request) => call("hostkeeper.operator.v1.Users/Disable", request),
      enable: (request) => call("hostkeeper.operator.v1.Users/Enable", request),
      resetPassword: (request) => call("hostkeeper.operator.v1.Users/ResetPassword", request),
      delete: (request) => call("hostkeeper.operator.v1.Users/Delete", request),
    }),
    xcode: Object.freeze({
      list: (request) => call("hostkeeper.operator.v1.Xcode/List", request),
      remove: (request) => call("hostkeeper.operator.v1.Xcode/Remove", request),
    }),
  });
}
