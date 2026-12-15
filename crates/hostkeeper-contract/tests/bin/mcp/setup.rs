//! What every case shares: the flags of `check`, the server of the `.mcp.json` example copied
//! with its catalog into a directory of its own beside `hk`, `hk`'s settings file under a home of
//! its own, the stand-in gateway, and the record of everything a server printed.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::ffi::OsString;
use std::fs;
use std::os::unix::fs::{PermissionsExt as _, symlink};
use std::path::{Path, PathBuf};

use serde_json::Value;

use crate::gateway::Gateway;

/// The operator token of the test: what the token file the settings file names holds, the one
/// bearer token the gateway may see, and a text no output may hold.
pub const TOKEN: &str = "hostkeeper-mcp-operator-token-of-the-test";

/// The flags of `check`.
pub struct Flags {
    /// `--mcp-json`: the `.mcp.json` example of the docs.
    pub mcp_json: PathBuf,
    /// `--instructions`: the instructions page `[api.mcp]` of docs.toml names.
    pub instructions: PathBuf,
    /// `--catalog`: the catalog of the server, which setup puts beside the server's copy.
    pub catalog: PathBuf,
    /// `--program NAME=PATH`, each: the file a name of the example stands for.
    pub programs: BTreeMap<String, PathBuf>,
}

impl Flags {
    /// The flags, from the arguments after `check`.
    pub fn parse(args: &[OsString]) -> Result<Flags, String> {
        let mut mcp_json = None;
        let mut instructions = None;
        let mut catalog = None;
        let mut programs = BTreeMap::new();
        let mut words = args.iter();
        while let Some(flag) = words.next() {
            let flag = flag.to_string_lossy();
            let value = words
                .next()
                .ok_or_else(|| format!("{flag} takes a value"))?;
            match flag.as_ref() {
                "--mcp-json" if mcp_json.is_none() => mcp_json = Some(PathBuf::from(value)),
                "--instructions" if instructions.is_none() => {
                    instructions = Some(PathBuf::from(value));
                }
                "--catalog" if catalog.is_none() => catalog = Some(PathBuf::from(value)),
                "--program" => {
                    let value = value.to_string_lossy();
                    let (name, path) = value
                        .split_once('=')
                        .filter(|(name, path)| !name.is_empty() && !path.is_empty())
                        .ok_or_else(|| format!("--program {value}: not NAME=PATH"))?;
                    if programs
                        .insert(name.to_owned(), PathBuf::from(path))
                        .is_some()
                    {
                        return Err(format!("--program {name} is given twice"));
                    }
                }
                _ => return Err(format!("{flag}: an unknown flag, or one given twice")),
            }
        }
        Ok(Flags {
            mcp_json: mcp_json.ok_or("--mcp-json is missing")?,
            instructions: instructions.ok_or("--instructions is missing")?,
            catalog: catalog.ok_or("--catalog is missing")?,
            programs,
        })
    }
}

/// Everything a case starts a server with, and what the servers printed.
pub struct Setup {
    /// The directory of the test, under the system's temporary directory; removed on drop.
    pub root: PathBuf,
    /// The PATH of every server: the server and its catalog under the example's name, and `hk`.
    pub bin: PathBuf,
    /// The HOME of every server, where `hk`'s settings file is.
    pub home: PathBuf,
    /// The example's `command`, the file name of the server in `bin`.
    pub command: String,
    /// The example's `args`.
    pub args: Vec<String>,
    /// This program, the command a case runs in place of `hk` to see what protomcp gives it.
    pub this: PathBuf,
    /// The catalog beside the server, parsed.
    pub catalog: Value,
    /// The catalog's bytes, as text.
    pub catalog_text: String,
    /// The instructions page, as text.
    pub instructions: String,
    /// The stand-in gateway the settings file points `hk` at.
    pub gateway: Gateway,
    /// Everything every server printed, on stdout and stderr, in the order the cases ran.
    pub printed: RefCell<Vec<String>>,
}

impl Setup {
    /// Reads the example, copies the server and its catalog, and writes the home.
    pub fn new(flags: &Flags) -> Result<Setup, String> {
        let example = read_text(&flags.mcp_json)?;
        let (command, args) = server_of(&example)?;
        let call = call_of(&args)?;
        let program = |name: &str| -> Result<PathBuf, String> {
            let path = flags.programs.get(name).ok_or_else(|| {
                format!("the example names {name}, and no --program {name}=PATH is given")
            })?;
            fs::canonicalize(path).map_err(|e| format!("{}: {e}", path.display()))
        };
        let server = program(&command)?;
        let hk = program(&call)?;
        let this = std::env::current_exe()
            .and_then(fs::canonicalize)
            .map_err(|e| format!("the path of this program: {e}"))?;

        // Named by this process's id, which no live process shares: a directory of that name is
        // the leftover of an ended run with the same id, removed before it is made again. Setup's
        // drop removes it at the end of the run.
        let root =
            std::env::temp_dir().join(format!("hostkeeper-contract-mcp-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        make_dir(&root, 0o700)?;
        let bin = root.join("bin");
        make_dir(&bin, 0o755)?;
        // The server and its catalog side by side under the example's name: protomcp started
        // with no --catalog reads `<its own path>.catalog.json`. The catalog is read from the
        // path `--catalog` gives, the build's own input, not looked for beside `server`.
        let catalog_from = flags.catalog.clone();
        let catalog_text = read_text(&catalog_from)?;
        let catalog: Value = serde_json::from_str(&catalog_text)
            .map_err(|e| format!("{}: not JSON: {e}", catalog_from.display()))?;
        copy(&server, &bin.join(&command), 0o755)?;
        copy(
            &catalog_from,
            &bin.join(format!("{command}.catalog.json")),
            0o644,
        )?;
        symlink(&hk, bin.join(&call)).map_err(|e| format!("a link to {}: {e}", hk.display()))?;

        let gateway = Gateway::start()?;
        let ca = root.join("ca.pem");
        write(&ca, gateway.ca_pem.as_bytes(), 0o644)?;
        let token = root.join("token");
        write(&token, format!("{TOKEN}\n").as_bytes(), 0o600)?;
        let home = root.join("home");
        make_dir(&home, 0o700)?;
        let own = home.join(".hostkeeper");
        make_dir(&own, 0o700)?;
        let settings = format!(
            "endpoint = {}\nca_file = {}\ntoken_file = {}\n",
            toml_string(&format!("https://127.0.0.1:{}", gateway.port)),
            toml_string(&ca.display().to_string()),
            toml_string(&token.display().to_string()),
        );
        write(&own.join("hk.toml"), settings.as_bytes(), 0o600)?;

        Ok(Setup {
            root,
            bin,
            home,
            command,
            args,
            this,
            catalog,
            catalog_text,
            instructions: read_text(&flags.instructions)?,
            gateway,
            printed: RefCell::new(Vec::new()),
        })
    }

    /// The catalog's tools.
    pub fn tools(&self) -> Vec<&Value> {
        self.catalog["tools"]
            .as_array()
            .map(|tools| tools.iter().collect())
            .unwrap_or_default()
    }

    /// The names of the catalog's tools of `access` (`read` or `write`), in the catalog's order.
    pub fn names_of(&self, access: &str) -> Vec<String> {
        self.tools()
            .into_iter()
            .filter(|tool| tool["access"] == access)
            .filter_map(|tool| tool["name"].as_str().map(str::to_owned))
            .collect()
    }

    /// The name of the catalog's tool of the method `method` (`<package>.<Service>/<Method>`).
    pub fn tool_of(&self, method: &str) -> Result<String, String> {
        self.tools()
            .into_iter()
            .find(|tool| tool["method"] == method)
            .and_then(|tool| tool["name"].as_str().map(str::to_owned))
            .ok_or_else(|| format!("the catalog has no tool of {method}"))
    }
}

/// The `command` and `args` of the example's one server, which names nothing else: no `env`, so
/// no endpoint, token or address is in it.
fn server_of(example: &str) -> Result<(String, Vec<String>), String> {
    let value: Value =
        serde_json::from_str(example).map_err(|e| format!("the example is not JSON: {e}"))?;
    let servers = value["mcpServers"]
        .as_object()
        .ok_or("the example has no object mcpServers")?;
    if servers.len() != 1 {
        return Err(format!(
            "the example names {} servers, not one",
            servers.len()
        ));
    }
    let server = servers
        .values()
        .next()
        .and_then(Value::as_object)
        .ok_or("the example's server is not an object")?;
    for (key, value) in server {
        match key.as_str() {
            "command" | "args" => {}
            "type" if value == "stdio" => {}
            _ => return Err(format!("the example's server has the key {key}: {value}")),
        }
    }
    let command = server
        .get("command")
        .and_then(Value::as_str)
        .ok_or("the example's server has no command")?
        .to_owned();
    let args = server
        .get("args")
        .and_then(Value::as_array)
        .ok_or("the example's server has no args")?
        .iter()
        .map(|word| word.as_str().map(str::to_owned))
        .collect::<Option<Vec<_>>>()
        .ok_or("an argument of the example is not a string")?;
    Ok((command, args))
}

/// The command line `--call` names in the example's arguments.
fn call_of(args: &[String]) -> Result<String, String> {
    args.iter()
        .position(|word| word == "--call")
        .and_then(|at| args.get(at + 1))
        .cloned()
        .ok_or_else(|| "the example's server is given no --call".to_owned())
}

/// `text` as a TOML basic string.
fn toml_string(text: &str) -> String {
    format!("\"{}\"", text.replace('\\', "\\\\").replace('"', "\\\""))
}

impl Drop for Setup {
    fn drop(&mut self) {
        // A directory that cannot be removed is left behind; the next run of the same id removes it.
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn read_text(path: &Path) -> Result<String, String> {
    fs::read_to_string(path).map_err(|e| format!("cannot read {}: {e}", path.display()))
}

fn make_dir(path: &Path, mode: u32) -> Result<(), String> {
    fs::create_dir(path).map_err(|e| format!("cannot make {}: {e}", path.display()))?;
    set_mode(path, mode)
}

fn write(path: &Path, bytes: &[u8], mode: u32) -> Result<(), String> {
    fs::write(path, bytes).map_err(|e| format!("cannot write {}: {e}", path.display()))?;
    set_mode(path, mode)
}

fn copy(from: &Path, to: &Path, mode: u32) -> Result<(), String> {
    fs::copy(from, to)
        .map_err(|e| format!("cannot copy {} to {}: {e}", from.display(), to.display()))?;
    set_mode(to, mode)
}

fn set_mode(path: &Path, mode: u32) -> Result<(), String> {
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .map_err(|e| format!("cannot set the mode of {}: {e}", path.display()))
}
