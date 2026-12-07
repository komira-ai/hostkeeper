//! The class of every method of `hostkeeper.operator.v1` as an MCP tool: the method option
//! `(buildrules.mcp.access)`, declared by `proto/buildrules/mcp/options.proto`, a byte-for-byte
//! copy of buildrules' file. buildrules' `protodoc catalog` lists a method as a tool when it is
//! `ACCESS_READ` or `ACCESS_WRITE` and leaves an `ACCESS_HIDDEN` one out.
//!
//! Every method carries a class, with its reason in the comment just above the option, one line
//! that opens with the class (`Read: `, `Write: `, `Hidden: `). A read's comment says "Changes
//! nothing" and a write's does not. A stream, a call held open, `Releases.Force` (every targeted
//! host at once, past the rollout and its hooks), a session-only method (a call with a token, as
//! a tool's, is refused) and a method whose request or reply reaches a secret are hidden.
//!
//! Each check is a function that returns what is wrong, run on the real protos (nothing) and on a
//! fixture made to break it (exactly that).

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use prost_reflect::{
    DescriptorPool, ExtensionDescriptor, Kind, MessageDescriptor, MethodDescriptor, Value,
};
use protox::file::{
    ChainFileResolver, File, FileResolver, GoogleFileResolver, IncludeFileResolver,
};

/// The package the checks are of.
const OPERATOR: &str = "hostkeeper.operator.v1";

/// The sha256 of `proto/buildrules/mcp/options.proto`, in lower-case hex, as buildrules' README
/// gives it. Written by hand: a change of the file is a change here and in buildrules.
const OPTIONS_SHA256: &str = "084d7ea26cf47a0107b481971c0493dadcc1904888b0311ee6fa0c1685732530";

/// `ACCESS_READ`, `ACCESS_WRITE` and `ACCESS_HIDDEN`, the values of `buildrules.mcp.Access`.
const READ: i32 = 1;
const WRITE: i32 = 2;
const HIDDEN: i32 = 3;

/// The methods of the package and how many are of each class, counted by hand from the protos.
const METHODS: usize = 111;
const READS: usize = 25;
const WRITES: usize = 61;

/// Every hidden method, as `Service.Method`, sorted.
const HIDDEN_METHODS: &[&str] = &[
    "ApiTokens.Create",
    "Console.Open",
    "Console.Probe",
    "Enrollment.List",
    "Enrollment.ListRecords",
    "Mdm.ConfirmEnrollment",
    "Mdm.CreatePushRequest",
    "Mdm.GetAbmPublicKey",
    "Mdm.PutAbmToken",
    "Mdm.PutName",
    "Mdm.PutPushCertificate",
    "Mdm.PutPushReply",
    "Mdm.PutSecret",
    "Mdm.PutSetting",
    "Mdm.Verify",
    "Releases.Force",
    "Releases.WaitConverged",
    "Repositories.Add",
    "Repositories.Discover",
    "Services.List",
    "Services.ListTrustedPublishers",
    "Ssh.SignUserCert",
    "Ssh.Tunnel",
    "Users.Create",
    "Users.ResetPassword",
];

/// Every method whose comment says "Changes nothing", sorted: the reads, and two hidden ones
/// (`Releases.WaitConverged`, held open; `Repositories.Discover`, which fetches a URL).
const SAYS_CHANGES_NOTHING: &[&str] = &[
    "Alerts.List",
    "ApiTokens.List",
    "Audit.List",
    "Console.List",
    "Hardware.Log",
    "HostGroups.Get",
    "HostGroups.List",
    "Hosts.Get",
    "Hosts.List",
    "Layout.Get",
    "Maintenance.Get",
    "Maintenance.List",
    "Mdm.ListDevices",
    "Mdm.ListEnrollmentRequests",
    "Mdm.ListSecrets",
    "Mdm.ListSettings",
    "Mdm.Status",
    "Releases.Converge",
    "Releases.GetRelease",
    "Releases.Status",
    "Releases.WaitConverged",
    "Repositories.Discover",
    "Repositories.Get",
    "Repositories.List",
    "Ssh.HostKeys",
    "Users.List",
    "Xcode.List",
];

/// The fields that hold a secret's value, by full name, sorted: none of them is marked
/// `(hostkeeper.secret)`, which would change how `hk` takes or prints them, so they are named here.
const SECRET_FIELDS: &[&str] = &[
    "hostkeeper.operator.v1.CreateApiTokenResponse.secret",
    "hostkeeper.operator.v1.CreateUserResponse.password",
    "hostkeeper.operator.v1.PutAbmTokenRequest.token_json",
    "hostkeeper.operator.v1.PutAbmTokenRequest.token_p7m",
    "hostkeeper.operator.v1.PutPushCertificateRequest.key_pem",
    "hostkeeper.operator.v1.PutSecretRequest.material",
    "hostkeeper.operator.v1.ResetPasswordResponse.password",
];

/// The fields a method reaches whose name has a word of [`SECRET_WORDS`] but that hold no
/// secret's value, by full name, sorted, each with why above it.
const NOT_SECRET: &[&str] = &[
    // sshd's password-authentication setting.
    "hostkeeper.agent.v1.SshAccess.password_auth",
    // whether an account has a secure token: a bool.
    "hostkeeper.agent.v1.UpdateAccountState.secure_token",
    // a path on the coordinator.
    "hostkeeper.operator.v1.AddRepositoryRequest.credential_file",
    // the token's name.
    "hostkeeper.operator.v1.AuditEntry.api_token",
    // the token's name and owner, not its value.
    "hostkeeper.operator.v1.CreateApiTokenResponse.token",
    // a path on the coordinator.
    "hostkeeper.operator.v1.DiscoverRepositoryRequest.credential_file",
    // the tokens' names and owners, not their values.
    "hostkeeper.operator.v1.ListApiTokensResponse.tokens",
    // what is shown of a secret, never its value.
    "hostkeeper.operator.v1.ListSecretsResponse.secrets",
    // what is shown of a secret, never its value.
    "hostkeeper.operator.v1.MdmStatusResponse.abm_token",
    // what is shown of a secret, never its value.
    "hostkeeper.operator.v1.MdmStatusResponse.dns_credential",
    // whether a nonce came: a bool.
    "hostkeeper.operator.v1.PendingEnrollment.mac_nonce_presented",
    // what is shown of a secret, never its value.
    "hostkeeper.operator.v1.PutAbmTokenResponse.secret",
    // what is shown of a secret, never its value.
    "hostkeeper.operator.v1.PutPushCertificateResponse.secret",
    // what is shown of a secret, never its value.
    "hostkeeper.operator.v1.PutSecretResponse.secret",
    // a time.
    "hostkeeper.operator.v1.UserInfo.password_valid_until_unix",
    // a path on the coordinator.
    "hostkeeper.release.v1.Repository.credential_file",
];

/// The words of a field name that may hold a secret, which [`unjudged_fields`] looks for.
const SECRET_WORDS: [&str; 10] = [
    "credential",
    "key_pem",
    "material",
    "nonce",
    "p7m",
    "passphrase",
    "password",
    "private",
    "secret",
    "token",
];

/// The fields of a page cursor, which hold no secret though their name has `token`.
const PAGE_CURSORS: [&str; 2] = ["next_page_token", "page_token"];

/// The include root of the protos.
fn proto_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("proto")
}

/// The set the crate embeds, decoded.
fn compiled() -> DescriptorPool {
    DescriptorPool::decode(hostkeeper_proto::FILE_DESCRIPTOR_SET).expect("the set decodes")
}

/// One fixture file, resolved before the include root, so it imports the real options.
struct Fixture(&'static str, String);

impl FileResolver for Fixture {
    fn open_file(&self, name: &str) -> Result<File, protox::Error> {
        if name == self.0 {
            File::from_source(name, &self.1)
        } else {
            Err(protox::Error::file_not_found(name))
        }
    }
}

/// The pool of a fixture file, with its comments.
fn fixture(name: &'static str, text: &str) -> DescriptorPool {
    let mut chain = ChainFileResolver::new();
    chain.add(Fixture(name, text.to_owned()));
    chain.add(IncludeFileResolver::new(proto_root()));
    chain.add(GoogleFileResolver::new());
    let mut compiler = protox::Compiler::with_file_resolver(chain);
    compiler.include_source_info(true);
    compiler.open_file(name).expect("the fixture compiles");
    compiler.descriptor_pool()
}

/// `(buildrules.mcp.access)` as the pool declares it.
fn access(pool: &DescriptorPool) -> ExtensionDescriptor {
    pool.get_extension_by_name("buildrules.mcp.access")
        .expect("(buildrules.mcp.access) is declared")
}

/// `Service.Method`.
fn name(method: &MethodDescriptor) -> String {
    format!("{}.{}", method.parent_service().name(), method.name())
}

/// Every method of `package`'s services.
fn methods(pool: &DescriptorPool, package: &str) -> Vec<MethodDescriptor> {
    pool.services()
        .filter(|s| s.package_name() == package)
        .flat_map(|s| s.methods().collect::<Vec<_>>())
        .collect()
}

/// The class a method carries: `None` without the option, else the number it is set to.
fn class(method: &MethodDescriptor, access: &ExtensionDescriptor) -> Option<i32> {
    let options = method.options();
    if !options.has_extension(access) {
        return None;
    }
    match options.get_extension(access).as_ref() {
        Value::EnumNumber(n) => Some(*n),
        _ => None,
    }
}

/// The names of the methods of `package` of class `want`, sorted.
fn of_class(pool: &DescriptorPool, package: &str, want: i32) -> Vec<String> {
    let access = access(pool);
    let mut out: Vec<String> = methods(pool, package)
        .iter()
        .filter(|m| class(m, &access) == Some(want))
        .map(name)
        .collect();
    out.sort();
    out
}

/// The leading comment of the element at `path` of the method's file, trimmed; empty when there
/// is none.
fn comment_at(method: &MethodDescriptor, path: &[i32]) -> String {
    let file = method.parent_file();
    file.file_descriptor_proto()
        .source_code_info
        .as_ref()
        .and_then(|info| info.location.iter().find(|l| l.path == path))
        .and_then(|l| l.leading_comments.as_deref())
        .unwrap_or_default()
        .trim()
        .to_owned()
}

/// The method's own comment, its description as a tool, with each run of white space one space.
fn method_comment(method: &MethodDescriptor) -> String {
    comment_at(method, method.path())
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

/// The comment above the method's `option (buildrules.mcp.access)`: the reason for its class.
fn reason(method: &MethodDescriptor, access: &ExtensionDescriptor) -> String {
    let number = i32::try_from(access.number()).expect("a field number fits an i32");
    // 4 is `MethodDescriptorProto.options`; an extension's path goes on with its number.
    let path: Vec<i32> = method.path().iter().copied().chain([4, number]).collect();
    comment_at(method, &path)
}

/// The word a reason opens with for each class.
fn reason_word(class: i32) -> &'static str {
    match class {
        READ => "Read: ",
        WRITE => "Write: ",
        _ => "Hidden: ",
    }
}

/// What is wrong with the classes of `package`: a method with no class or `ACCESS_UNSPECIFIED`
/// (a zero set and no option read alike), a number the enum does not define, no reason, and a
/// reason that is not one line of 8 to 160 characters opening with its class's word.
fn class_problems(pool: &DescriptorPool, package: &str) -> Vec<String> {
    let access = access(pool);
    let mut out = Vec::new();
    for method in methods(pool, package) {
        let who = name(&method);
        let class = match class(&method, &access) {
            None | Some(0) => {
                out.push(format!("{who}: no access class"));
                continue;
            }
            Some(n @ (READ | WRITE | HIDDEN)) => n,
            Some(n) => {
                out.push(format!("{who}: class {n}, not READ, WRITE or HIDDEN"));
                continue;
            }
        };
        let reason = reason(&method, &access);
        let chars = reason.chars().count();
        if reason.is_empty() {
            out.push(format!("{who}: no reason above the option"));
        } else if reason.contains('\n') {
            out.push(format!("{who}: the reason is not one line"));
        } else if !(8..=160).contains(&chars) {
            out.push(format!(
                "{who}: the reason is {chars} characters, not 8 to 160"
            ));
        } else if !reason.starts_with(reason_word(class)) {
            out.push(format!(
                "{who}: the reason does not open with {:?}",
                reason_word(class)
            ));
        }
    }
    out
}

/// Whether a comment says "Changes nothing", white space between the words read as one space.
fn says_changes_nothing(method: &MethodDescriptor) -> bool {
    method_comment(method).contains("Changes nothing")
}

/// Where the class and the comment disagree: a read whose comment does not say "Changes
/// nothing", a write whose comment does. A hidden method is no tool, so its comment may say
/// either.
fn comment_disagreements(pool: &DescriptorPool, package: &str) -> Vec<String> {
    let access = access(pool);
    let mut out = Vec::new();
    for method in methods(pool, package) {
        let says = says_changes_nothing(&method);
        match class(&method, &access) {
            Some(READ) if !says => out.push(format!(
                "{}: ACCESS_READ, but the comment does not say \"Changes nothing\"",
                name(&method)
            )),
            Some(WRITE) if says => out.push(format!(
                "{}: ACCESS_WRITE, but the comment says \"Changes nothing\"",
                name(&method)
            )),
            _ => {}
        }
    }
    out
}

/// The methods of `package` that a catalog would list (`ACCESS_READ`, `ACCESS_WRITE`), sorted.
fn tools(pool: &DescriptorPool, package: &str) -> Vec<String> {
    let mut out = of_class(pool, package, READ);
    out.extend(of_class(pool, package, WRITE));
    out.sort();
    out
}

/// The methods that stream, either way, and are not hidden.
fn streams_listed(pool: &DescriptorPool, package: &str) -> Vec<String> {
    let access = access(pool);
    methods(pool, package)
        .iter()
        .filter(|m| m.is_client_streaming() || m.is_server_streaming())
        .filter(|m| class(m, &access) != Some(HIDDEN))
        .map(name)
        .collect()
}

/// The methods whose comment says they are session-only and are not hidden: a tool calls with a
/// token, which such a method refuses.
fn session_only_listed(pool: &DescriptorPool, package: &str) -> Vec<String> {
    let access = access(pool);
    methods(pool, package)
        .iter()
        .filter(|m| method_comment(m).to_lowercase().contains("session-only"))
        .filter(|m| class(m, &access) != Some(HIDDEN))
        .map(name)
        .collect()
}

/// Every field a message reaches, by full name: its own, and those of every message its fields
/// hold, however deep; a message that holds itself is walked once.
fn reached_fields(message: &MessageDescriptor, seen: &mut BTreeSet<String>) -> BTreeSet<String> {
    let mut out = BTreeSet::new();
    if !seen.insert(message.full_name().to_owned()) {
        return out;
    }
    for field in message.fields() {
        out.insert(field.full_name().to_owned());
        if let Kind::Message(inner) = field.kind() {
            out.extend(reached_fields(&inner, seen));
        }
    }
    out
}

/// Every field a method's request or reply reaches.
fn method_fields(method: &MethodDescriptor) -> BTreeSet<String> {
    let mut seen = BTreeSet::new();
    let mut out = reached_fields(&method.input(), &mut seen);
    out.extend(reached_fields(&method.output(), &mut seen));
    out
}

/// Every field marked `(hostkeeper.secret) = true`, by full name; none when the option is not
/// declared.
fn marked_secret(pool: &DescriptorPool) -> BTreeSet<String> {
    let Some(secret) = pool.get_extension_by_name("hostkeeper.secret") else {
        return BTreeSet::new();
    };
    pool.all_messages()
        .flat_map(|m| m.fields().collect::<Vec<_>>())
        .filter(|f| f.options().get_extension(&secret).as_ref() == &Value::Bool(true))
        .map(|f| f.full_name().to_owned())
        .collect()
}

/// The methods that are not hidden and whose request or reply reaches a secret: a field of
/// `secrets` or one marked `(hostkeeper.secret)`.
fn secrets_listed(pool: &DescriptorPool, package: &str, secrets: &[&str]) -> Vec<String> {
    let access = access(pool);
    let mut secret: BTreeSet<String> = marked_secret(pool);
    secret.extend(secrets.iter().map(|s| (*s).to_owned()));
    let mut out = Vec::new();
    for method in methods(pool, package) {
        if class(&method, &access) == Some(HIDDEN) {
            continue;
        }
        for field in method_fields(&method).intersection(&secret) {
            out.push(format!(
                "{}: listed as a tool, but reaches the secret {field}",
                name(&method)
            ));
        }
    }
    out
}

/// The methods whose request or reply reaches a secret, whatever their class, sorted.
fn reaching_secrets(pool: &DescriptorPool, package: &str, secrets: &[&str]) -> Vec<String> {
    let mut secret: BTreeSet<String> = marked_secret(pool);
    secret.extend(secrets.iter().map(|s| (*s).to_owned()));
    let mut out: Vec<String> = methods(pool, package)
        .iter()
        .filter(|m| !method_fields(m).is_disjoint(&secret))
        .map(name)
        .collect();
    out.sort();
    out
}

/// The fields a method of `package` reaches whose name has a word of [`SECRET_WORDS`] and that
/// neither `secrets`, `not_secret` nor `(hostkeeper.secret)` judges, nor is a page cursor, sorted.
fn unjudged_fields(
    pool: &DescriptorPool,
    package: &str,
    secrets: &[&str],
    not_secret: &[&str],
) -> Vec<String> {
    let marked = marked_secret(pool);
    let mut reached = BTreeSet::new();
    for method in methods(pool, package) {
        reached.extend(method_fields(&method));
    }
    reached
        .into_iter()
        .filter(|full| {
            let field = full.rsplit('.').next().unwrap_or_default();
            SECRET_WORDS.iter().any(|w| field.contains(w)) && !PAGE_CURSORS.contains(&field)
        })
        .filter(|full| {
            !marked.contains(full)
                && !secrets.contains(&full.as_str())
                && !not_secret.contains(&full.as_str())
        })
        .collect()
}

/// The round constants of SHA-256 (FIPS 180-4, 4.2.2).
const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
];

/// The sha256 of `bytes`, in lower-case hex (FIPS 180-4, 6.2): written here, so the hash of one
/// file needs no dependency of the crate; the test holds it to the standard's examples.
fn sha256_hex(bytes: &[u8]) -> String {
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bits = u64::try_from(bytes.len()).expect("a length fits a u64") * 8;
    let mut padded = bytes.to_vec();
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bits.to_be_bytes());
    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for (i, word) in block.chunks_exact(4).enumerate() {
            w[i] = u32::from_be_bytes([word[0], word[1], word[2], word[3]]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for (k, wi) in K.iter().zip(w) {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(*k)
                .wrapping_add(wi);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        for (x, y) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *x = x.wrapping_add(y);
        }
    }
    let mut out = String::with_capacity(64);
    for word in h {
        write!(out, "{word:08x}").expect("writing to a String");
    }
    out
}

/// Catches: a method of `hostkeeper.operator.v1` with no class, `ACCESS_UNSPECIFIED`, no reason
/// or a reason that does not say its class in one line, and a class changed without this list.
#[test]
fn every_method_is_classified() {
    let pool = compiled();
    assert_eq!(class_problems(&pool, OPERATOR), Vec::<String>::new());
    assert_eq!(methods(&pool, OPERATOR).len(), METHODS);
    assert_eq!(of_class(&pool, OPERATOR, READ).len(), READS);
    assert_eq!(of_class(&pool, OPERATOR, WRITE).len(), WRITES);
    assert_eq!(of_class(&pool, OPERATOR, HIDDEN), HIDDEN_METHODS);
    assert_eq!(READS + WRITES + HIDDEN_METHODS.len(), METHODS);

    // "Write: " is 7 characters: 160 in all, then 161.
    let long = format!("Write: {}", "x".repeat(153));
    let too_long = format!("Write: {}", "x".repeat(154));
    let text = format!(
        r#"syntax = "proto3";
package f.v1;
import "buildrules/mcp/options.proto";
service S {{
  // Changes nothing.
  rpc Bare(M) returns (M);
  // Changes nothing.
  rpc Unspecified(M) returns (M) {{
    // Read: left at zero.
    option (buildrules.mcp.access) = ACCESS_UNSPECIFIED;
  }}
  // Changes nothing.
  rpc NoReason(M) returns (M) {{
    option (buildrules.mcp.access) = ACCESS_READ;
  }}
  // Sets it.
  rpc WrongWord(M) returns (M) {{
    // Read: sets it.
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }}
  // Sets it.
  rpc Short(M) returns (M) {{
    // Write:
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }}
  // Sets it.
  rpc TwoLines(M) returns (M) {{
    // Write: sets it,
    // over two lines.
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }}
  // Sets it.
  rpc Long(M) returns (M) {{
    // {long}
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }}
  // Sets it.
  rpc TooLong(M) returns (M) {{
    // {too_long}
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }}
  // Sets it.
  rpc Shortest(M) returns (M) {{
    // Hidden:x
    option (buildrules.mcp.access) = ACCESS_HIDDEN;
  }}
  // Changes nothing.
  rpc Good(M) returns (M) {{
    // Read: answers M; changes nothing.
    option (buildrules.mcp.access) = ACCESS_READ;
  }}
}}
message M {{}}
"#
    );
    let pool = fixture("f.proto", &text);
    assert_eq!(
        class_problems(&pool, "f.v1"),
        [
            "S.Bare: no access class",
            "S.Unspecified: no access class",
            "S.NoReason: no reason above the option",
            "S.WrongWord: the reason does not open with \"Write: \"",
            "S.Short: the reason is 6 characters, not 8 to 160",
            "S.TwoLines: the reason is not one line",
            "S.TooLong: the reason is 161 characters, not 8 to 160",
            "S.Shortest: the reason does not open with \"Hidden: \"",
        ]
    );
    assert_eq!(of_class(&pool, "f.v1", READ), ["S.Good", "S.NoReason"]);
}

/// Catches: a copy of options.proto that is not buildrules' file byte for byte, and a compiled
/// option that is not the one buildrules' catalog reads (extension 50300 of `MethodOptions`, of
/// the enum `Access` with its four values).
#[test]
fn options_proto_hash_matches() {
    let path = proto_root().join("buildrules/mcp/options.proto");
    let bytes = std::fs::read(&path).expect("read the copy of options.proto");
    assert_eq!(sha256_hex(&bytes), OPTIONS_SHA256);

    // The hash is the standard one: the examples of FIPS 180-4 (one block, two blocks, and the
    // empty input), and a million bytes, whose padding crosses many blocks. And it is of the
    // bytes: one byte more is another hash.
    assert_eq!(
        sha256_hex(b""),
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    );
    assert_eq!(
        sha256_hex(b"abc"),
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    );
    assert_eq!(
        sha256_hex(b"abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq"),
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"
    );
    assert_eq!(
        sha256_hex(&vec![b'a'; 1_000_000]),
        "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
    );
    let mut changed = bytes.clone();
    changed.push(b'\n');
    assert_ne!(sha256_hex(&changed), OPTIONS_SHA256);

    let pool = compiled();
    let access = access(&pool);
    assert_eq!(access.number(), 50300);
    assert_eq!(
        access.containing_message().full_name(),
        "google.protobuf.MethodOptions"
    );
    let Kind::Enum(values) = access.kind() else {
        panic!("(buildrules.mcp.access) is not an enum");
    };
    assert_eq!(values.full_name(), "buildrules.mcp.Access");
    let named: Vec<(String, i32)> = values
        .values()
        .map(|v| (v.name().to_owned(), v.number()))
        .collect();
    assert_eq!(
        named,
        [
            ("ACCESS_UNSPECIFIED".to_owned(), 0),
            ("ACCESS_READ".to_owned(), READ),
            ("ACCESS_WRITE".to_owned(), WRITE),
            ("ACCESS_HIDDEN".to_owned(), HIDDEN),
        ]
    );
}

/// Catches: a read whose comment does not say "Changes nothing" and a write whose comment does,
/// which buildrules' catalog refuses; and a comment that starts or stops saying it without this
/// list.
#[test]
fn read_class_matches_changes_nothing_comment() {
    let pool = compiled();
    assert_eq!(comment_disagreements(&pool, OPERATOR), Vec::<String>::new());
    let mut says: Vec<String> = methods(&pool, OPERATOR)
        .iter()
        .filter(|m| says_changes_nothing(m))
        .map(name)
        .collect();
    says.sort();
    assert_eq!(says, SAYS_CHANGES_NOTHING);
    // Every read says it; of the methods that say it, the others are hidden.
    let reads = of_class(&pool, OPERATOR, READ);
    let hidden_saying: Vec<&String> = says.iter().filter(|m| !reads.contains(m)).collect();
    assert_eq!(
        hidden_saying,
        ["Releases.WaitConverged", "Repositories.Discover"]
    );

    let pool = fixture(
        "c.proto",
        r#"syntax = "proto3";
package c.v1;
import "buildrules/mcp/options.proto";
service S {
  // Answers M.
  rpc ReadSilent(M) returns (M) {
    // Read: answers M.
    option (buildrules.mcp.access) = ACCESS_READ;
  }
  // Sets M. Changes nothing.
  rpc WriteSaying(M) returns (M) {
    // Write: sets M.
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }
  // Answers M. Changes
  // nothing.
  rpc ReadAcrossLines(M) returns (M) {
    // Read: answers M; changes nothing.
    option (buildrules.mcp.access) = ACCESS_READ;
  }
  // Holds the call. Changes nothing.
  rpc HiddenSaying(M) returns (M) {
    // Hidden: held open.
    option (buildrules.mcp.access) = ACCESS_HIDDEN;
  }
  // Sets M.
  rpc HiddenSilent(M) returns (M) {
    // Hidden: doubtful.
    option (buildrules.mcp.access) = ACCESS_HIDDEN;
  }
  // Answers M. changes nothing.
  rpc ReadLowerCase(M) returns (M) {
    // Read: answers M.
    option (buildrules.mcp.access) = ACCESS_READ;
  }
}
message M {}
"#,
    );
    assert_eq!(
        comment_disagreements(&pool, "c.v1"),
        [
            "S.ReadSilent: ACCESS_READ, but the comment does not say \"Changes nothing\"",
            "S.WriteSaying: ACCESS_WRITE, but the comment says \"Changes nothing\"",
            "S.ReadLowerCase: ACCESS_READ, but the comment does not say \"Changes nothing\"",
        ]
    );
}

/// Catches: `Releases.Force`, `Ssh.Tunnel` or `Releases.WaitConverged` listed as a tool, any
/// stream or session-only method listed, and the call held open longest after them
/// (`Console.Probe`) listed.
#[test]
fn force_and_ssh_tunnel_and_wait_converged_not_listed() {
    let pool = compiled();
    let listed = tools(&pool, OPERATOR);
    for method in [
        "Releases.Force",
        "Ssh.Tunnel",
        "Releases.WaitConverged",
        "Console.Probe",
    ] {
        assert!(!listed.iter().any(|m| m == method), "{method} is a tool");
        assert!(HIDDEN_METHODS.contains(&method), "{method}");
    }
    assert_eq!(listed.len(), READS + WRITES);
    assert_eq!(streams_listed(&pool, OPERATOR), Vec::<String>::new());
    assert_eq!(session_only_listed(&pool, OPERATOR), Vec::<String>::new());
    // The checks above see what they look for: the package has a stream and session-only
    // methods, all hidden.
    let tunnel = pool
        .get_service_by_name("hostkeeper.operator.v1.Ssh")
        .and_then(|s| s.methods().find(|m| m.name() == "Tunnel"))
        .expect("Ssh.Tunnel");
    assert!(tunnel.is_client_streaming() && tunnel.is_server_streaming());
    let session_only = methods(&pool, OPERATOR)
        .iter()
        .filter(|m| method_comment(m).to_lowercase().contains("session-only"))
        .count();
    assert_eq!(session_only, 10);

    let pool = fixture(
        "t.proto",
        r#"syntax = "proto3";
package t.v1;
import "buildrules/mcp/options.proto";
service S {
  // Takes a stream. Changes nothing.
  rpc Up(stream M) returns (M) {
    // Read: counts what came; changes nothing.
    option (buildrules.mcp.access) = ACCESS_READ;
  }
  // Answers a stream.
  rpc Down(M) returns (stream M) {
    // Write: sends M each time.
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }
  // Both ways.
  rpc Both(stream M) returns (stream M) {
    // Hidden: a stream both ways.
    option (buildrules.mcp.access) = ACCESS_HIDDEN;
  }
  // Sets M. Session-only.
  rpc Signed(M) returns (M) {
    // Write: sets M.
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }
  // Sets M; session-only, as Signed is.
  rpc SignedHidden(M) returns (M) {
    // Hidden: session-only.
    option (buildrules.mcp.access) = ACCESS_HIDDEN;
  }
}
message M {}
"#,
    );
    assert_eq!(streams_listed(&pool, "t.v1"), ["S.Up", "S.Down"]);
    assert_eq!(session_only_listed(&pool, "t.v1"), ["S.Signed"]);
    assert_eq!(tools(&pool, "t.v1"), ["S.Down", "S.Signed", "S.Up"]);
}

/// Catches: a method whose request or reply reaches a secret's value (a password, a token's
/// value, a private key, the ABM token, MDM secret material, a field marked
/// `(hostkeeper.secret)`) listed as a tool, however deep the field; and a new field whose name
/// looks like a secret's that is not judged here, secret or not.
#[test]
fn secret_field_methods_excluded() {
    let pool = compiled();
    assert_eq!(
        secrets_listed(&pool, OPERATOR, SECRET_FIELDS),
        Vec::<String>::new()
    );
    assert_eq!(
        unjudged_fields(&pool, OPERATOR, SECRET_FIELDS, NOT_SECRET),
        Vec::<String>::new()
    );
    assert_eq!(
        reaching_secrets(&pool, OPERATOR, SECRET_FIELDS),
        [
            "ApiTokens.Create",
            "Mdm.PutAbmToken",
            "Mdm.PutPushCertificate",
            "Mdm.PutSecret",
            "Users.Create",
            "Users.ResetPassword",
        ]
    );
    // Every field named is one of the protos', and none is judged both ways.
    let all: BTreeSet<String> = pool
        .all_messages()
        .flat_map(|m| m.fields().collect::<Vec<_>>())
        .map(|f| f.full_name().to_owned())
        .collect();
    for field in SECRET_FIELDS.iter().chain(NOT_SECRET) {
        assert!(all.contains(*field), "{field} is no field of the protos");
    }
    for field in SECRET_FIELDS {
        assert!(!NOT_SECRET.contains(field), "{field} is judged both ways");
    }

    let pool = fixture(
        "g.proto",
        r#"syntax = "proto3";
package g.v1;
import "buildrules/mcp/options.proto";
import "hostkeeper/options.proto";
service S {
  // Answers Outer. Changes nothing.
  rpc Nested(Empty) returns (Outer) {
    // Read: answers Outer; changes nothing.
    option (buildrules.mcp.access) = ACCESS_READ;
  }
  // Logs in.
  rpc Marked(Login) returns (Empty) {
    // Write: logs in.
    option (buildrules.mcp.access) = ACCESS_WRITE;
  }
  // Logs in and answers Outer.
  rpc Hidden(Login) returns (Outer) {
    // Hidden: holds a secret.
    option (buildrules.mcp.access) = ACCESS_HIDDEN;
  }
  // Answers a chain. Changes nothing.
  rpc Loop(Node) returns (Empty) {
    // Read: walks a chain; changes nothing.
    option (buildrules.mcp.access) = ACCESS_READ;
  }
}
message Empty {}
message Outer { Inner inner = 1; string page_token = 2; }
message Inner { string password = 1; uint64 password_set_unix = 2; }
message Login { bytes key = 1 [(hostkeeper.secret) = true]; }
message Node { Node next = 1; string name = 2; }
"#,
    );
    let secrets = ["g.v1.Inner.password"];
    assert_eq!(
        secrets_listed(&pool, "g.v1", &secrets),
        [
            "S.Nested: listed as a tool, but reaches the secret g.v1.Inner.password",
            "S.Marked: listed as a tool, but reaches the secret g.v1.Login.key",
        ]
    );
    assert_eq!(
        reaching_secrets(&pool, "g.v1", &secrets),
        ["S.Hidden", "S.Marked", "S.Nested"]
    );
    // Not named, the field is not judged; nor is the time next to it, until it is.
    assert_eq!(
        unjudged_fields(&pool, "g.v1", &[], &[]),
        ["g.v1.Inner.password", "g.v1.Inner.password_set_unix"]
    );
    assert_eq!(
        unjudged_fields(&pool, "g.v1", &secrets, &["g.v1.Inner.password_set_unix"]),
        Vec::<String>::new()
    );
}
