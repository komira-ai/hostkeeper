# =============================================================================
# limits.mojo -- the paths and the size limits of the routes, as crates/hostkeeper-coordinator names them.
# =============================================================================
#
# The constants of http.rs, login.rs, login_routes.rs and service.rs that more than one module of this package reads. A
# module that alone reads a constant keeps it.
# =============================================================================

comptime DESIRED_PATH: StaticString = "/v1/desired"
comptime STATUS_PATH: StaticString = "/v1/status"
comptime CONVERGENCE_PATH: StaticString = "/v1/convergence"
comptime OPERATOR_PATH: StaticString = "/v1/operator"
comptime VERSION_PATH: StaticString = "/v1/version"
comptime LOGIN_PATH: StaticString = "/v1/login"
comptime LOGOUT_PATH: StaticString = "/v1/logout"
comptime SESSION_PATH: StaticString = "/v1/session"
comptime PASSWORD_PATH: StaticString = "/v1/password"

comptime MAX_DESIRED_BYTES: Int = 4096
"""The body of `POST /v1/desired`."""
comptime MAX_OPERATOR_BYTES: Int = 4096
"""The body of `POST /v1/operator`, and of an operator call of the gateway that sets nothing."""
comptime MAX_SET_DESIRED_BYTES: Int = 256 * 1024
"""The body of the operator's `SetDesired` and `Repositories.Put`."""
comptime MAX_HOST_GROUPS_PUT_BYTES: Int = 64 * 1024
"""The body of the operator's `HostGroups.Put`."""
comptime MAX_LOGIN_BYTES: Int = 4096
"""The body of a login, a password change."""
comptime MAX_BEARER_BYTES: Int = 8192
"""A bearer token longer than this is refused unread (the Rust `MAX_BEARER_BYTES`)."""
comptime COOKIE_NAME: StaticString = "__Host-hk_session"
comptime CSRF_HEADER: StaticString = "x-hk-csrf"
