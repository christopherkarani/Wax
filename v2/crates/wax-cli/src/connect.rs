//! Setting up Claude Code so that it uses Wax: the tools for its agent, and the hooks that save
//! every conversation and begin each with what was said before.
//!
//! The hooks go into its settings, a file that people edit too. Everything that is not from Wax
//! stays there as it is.

use serde_json::{Map, Value, json};
use std::{
    fs,
    io::Write,
    path::{Path, PathBuf},
    process::{Command, Stdio},
};

/// What Claude Code has of Wax.
#[derive(Debug, PartialEq)]
pub struct State {
    /// Claude Code is on this computer.
    pub there: bool,
    pub tools: Tools,
    pub hooks: Hooks,
}
#[derive(Debug, PartialEq)]
pub enum Tools {
    None,
    Ours,
    /// Something else goes by the name of Wax, such as Wax 1. How it is started.
    Other(String),
}
#[derive(Debug, PartialEq)]
pub enum Hooks {
    None,
    Ours,
    /// Those of a program or for a store that is somewhere else.
    Old,
}

pub struct ClaudeCode {
    /// The folder with its settings, and the file with its servers.
    settings: PathBuf,
    servers: PathBuf,
    /// The words that start this program for the store in use.
    wax: Vec<String>,
}

/// The moments at which Claude Code runs `wax hook`: what sort of them, whether it goes on in the
/// meantime, and after how many seconds it gives up.
const MOMENTS: [(&str, Option<&str>, bool, u32); 4] = [
    // Not when a conversation goes on, because then the agent has it all in front of it.
    ("SessionStart", Some("startup|clear"), false, 10),
    ("UserPromptSubmit", None, false, 10),
    ("Stop", None, true, 120),
    ("SessionEnd", None, false, 10),
];
/// The end of each command, by which Wax knows its own.
const HOOK: &str = "hook claude-code";

impl ClaudeCode {
    /// For the store in this folder, or the usual one.
    pub fn new(store: Option<&Path>) -> Result<Self, String> {
        let home = std::env::home_dir()
            .filter(|h| h.is_absolute())
            .ok_or("it is not clear whose computer this is")?;
        let own = std::env::var_os("CLAUDE_CONFIG_DIR").filter(|d| !d.is_empty()).map(PathBuf::from);
        let servers = own.as_ref().unwrap_or(&home).join(".claude.json");
        let settings = own.unwrap_or_else(|| home.join(".claude")).join("settings.json");
        let mut wax = vec![word(&this_program()?)?];
        if let Some(store) = store {
            let whole = std::path::absolute(store).map_err(|e| e.to_string())?;
            wax.extend(["--store".into(), word(&whole)?]);
        }
        Ok(Self { settings, servers, wax })
    }

    pub fn state(&self) -> Result<State, String> {
        let server = read(&self.servers)?.and_then(|s| s.get("mcpServers")?.get("wax").cloned());
        let tools = match server {
            None => Tools::None,
            Some(s) => {
                let args = s["args"].as_array().into_iter().flatten();
                let words: Vec<&str> =
                    [&s["command"]].into_iter().chain(args).filter_map(Value::as_str).collect();
                match words == self.server() {
                    true => Tools::Ours,
                    // Another copy of this program, or another store.
                    false if words.last() == Some(&"mcp") && is_wax(words[0]) => Tools::None,
                    false if words.is_empty() => Tools::Other(s["url"].as_str().unwrap_or("?").to_owned()),
                    false => Tools::Other(words.join(" ")),
                }
            }
        };
        let settings = read(&self.settings)?.unwrap_or_default();
        let hooks = match without_hooks(settings.clone()).1 {
            0 => Hooks::None,
            n if n == MOMENTS.len() && self.has_hooks(&settings) => Hooks::Ours,
            _ => Hooks::Old,
        };
        let there = self.settings.parent().is_some_and(Path::is_dir) || program().is_some();
        Ok(State { there, tools, hooks })
    }

    /// Sets up both. What else goes by the name of Wax is only replaced if `replace` says so.
    pub fn connect(&self, replace: bool) -> Result<(), String> {
        let state = self.state()?;
        if let (Tools::Other(other), false) = (&state.tools, replace) {
            return Err(format!(
                "Claude Code already has a server called wax, which is started with:\n  {other}\nTo use this one instead, add --replace."
            ));
        }
        if state.hooks != Hooks::Ours {
            self.change_hooks(|s| self.with_hooks(s))?;
        }
        if state.tools != Tools::Ours {
            // It does not replace one that it has already, and it is no matter if it has none.
            let _ = claude(&["mcp", "remove", "--scope", "user", "wax"]);
            let mut add = vec!["mcp", "add", "--scope", "user", "wax", "--"];
            add.extend(self.server());
            claude(&add)?;
        }
        Ok(())
    }

    /// Takes both away again, but not a server that is not ours.
    pub fn disconnect(&self) -> Result<(), String> {
        self.change_hooks(|s| Ok(without_hooks(s).0))?;
        if self.state()?.tools == Tools::Ours {
            claude(&["mcp", "remove", "--scope", "user", "wax"])?;
        }
        Ok(())
    }

    fn server(&self) -> Vec<&str> {
        self.wax.iter().map(String::as_str).chain(["mcp"]).collect()
    }

    fn with_hooks(&self, settings: Map<String, Value>) -> Result<Map<String, Value>, String> {
        let odd = || format!("the hooks in {} are not what Claude Code expects", self.settings.display());
        let mut settings = without_hooks(settings).0;
        let hooks = settings.entry("hooks").or_insert_with(|| json!({})).as_object_mut().ok_or_else(odd)?;
        for (moment, kind, on_the_side, seconds) in MOMENTS {
            let mut hook = json!({"type": "command", "command": self.hook(), "timeout": seconds});
            if cfg!(windows) {
                // There it is not known which shell runs a command, so do without one.
                hook["command"] = self.wax[0].clone().into();
                hook["args"] = self.wax[1..].iter().map(String::as_str).chain(HOOK.split(' ')).collect();
            }
            if on_the_side {
                hook["async"] = true.into();
            }
            let mut group = json!({ "hooks": [hook] });
            if let Some(kind) = kind {
                group["matcher"] = kind.into();
            }
            hooks.entry(moment).or_insert_with(|| json!([])).as_array_mut().ok_or_else(odd)?.push(group);
        }
        Ok(settings)
    }

    /// Whether all are there the way they should be, among whatever else there is.
    fn has_hooks(&self, settings: &Map<String, Value>) -> bool {
        let own = self.with_hooks(Map::new()).unwrap_or_default();
        MOMENTS.iter().all(|(moment, ..)| {
            let there = settings.get("hooks").and_then(|h| h[moment].as_array());
            there.is_some_and(|all| all.contains(&own["hooks"][moment][0]))
        })
    }

    /// What a shell should run. If Wax is no longer there, or is too old to know what to do,
    /// Claude Code must not take that for an objection.
    fn hook(&self) -> String {
        let words: Vec<String> = self.wax.iter().map(|w| quoted(w)).collect();
        format!("{} {HOOK} || true", words.join(" "))
    }

    fn change_hooks(
        &self,
        change: impl Fn(Map<String, Value>) -> Result<Map<String, Value>, String>,
    ) -> Result<(), String> {
        let old = read(&self.settings)?;
        let new = change(old.clone().unwrap_or_default())?;
        if new == old.unwrap_or_default() {
            return Ok(());
        }
        let text = serde_json::to_string_pretty(&new).map_err(|e| e.to_string())? + "\n";
        replace(&self.settings, &text).map_err(|e| format!("{}: {e}", self.settings.display()))
    }
}

/// Settings without the hooks of Wax, and without what is then empty because of that. Also says how
/// many there were.
fn without_hooks(mut settings: Map<String, Value>) -> (Map<String, Value>, usize) {
    let is_ours = |hook: &Value| {
        let args = hook["args"].as_array().into_iter().flatten();
        let words: Vec<&str> = [&hook["command"]].into_iter().chain(args).filter_map(Value::as_str).collect();
        let whole = words.join(" ");
        whole.trim_end_matches(" || true").ends_with(HOOK) && whole.to_lowercase().contains("wax")
    };
    let Some(Value::Object(hooks)) = settings.get_mut("hooks") else { return (settings, 0) };
    let mut gone = 0;
    hooks.retain(|_, groups| {
        let Value::Array(groups) = groups else { return true };
        let before = groups.len();
        groups.retain_mut(|group| {
            let Some(Value::Array(all)) = group.get_mut("hooks") else { return true };
            let before = all.len();
            all.retain(|h| !is_ours(h));
            gone += before - all.len();
            all.len() == before || !all.is_empty()
        });
        groups.len() == before || !groups.is_empty()
    });
    if gone > 0 && hooks.is_empty() {
        settings.shift_remove("hooks");
    }
    (settings, gone)
}

/// Reads a file with an object in JSON. `None` if there is no such file.
fn read(file: &Path) -> Result<Option<Map<String, Value>>, String> {
    let wrong = |why: String| format!("{} cannot be read, so nothing was changed: {why}", file.display());
    match fs::read_to_string(file) {
        Ok(t) if t.trim().is_empty() => Ok(None),
        Ok(t) => {
            serde_json::from_str(t.trim_start_matches('\u{feff}')).map(Some).map_err(|e| wrong(e.to_string()))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(wrong(e.to_string())),
    }
}

/// Puts a new text in a file, all of it or nothing.
fn replace(file: &Path, text: &str) -> std::io::Result<()> {
    // Some keep their settings elsewhere, with a link to them here.
    let file = file.canonicalize().unwrap_or_else(|_| file.into());
    let folder = file.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(folder)?;
    let new = folder.join(format!(".settings-{}.wax", std::process::id()));
    let write = || {
        let mut f = fs::File::create(&new)?;
        if let Ok(old) = fs::metadata(&file) {
            f.set_permissions(old.permissions())?;
        }
        f.write_all(text.as_bytes())?;
        f.sync_all()?;
        fs::rename(&new, &file)
    };
    write().inspect_err(|_| _ = fs::remove_file(&new))
}

/// Runs the command of Claude Code itself, which knows how to change a file that it has open.
fn claude(args: &[&str]) -> Result<(), String> {
    let by_hand = || {
        let words: Vec<String> = args.iter().map(|a| quoted(a)).collect();
        format!("claude {}", words.join(" "))
    };
    let Some(program) = program() else {
        return Err(format!("the claude command was not found. Run this where you use it:\n  {}", by_hand()));
    };
    // It may be a script that needs a program from the same folder.
    let path = std::env::var_os("PATH").unwrap_or_default();
    let all = program.parent().map(PathBuf::from).into_iter().chain(std::env::split_paths(&path));
    let path = std::env::join_paths(all).unwrap_or(path);
    let done = Command::new(program).args(args).env("PATH", path).stdin(Stdio::null()).output();
    let done = done.map_err(|e| e.to_string())?;
    if done.status.success() {
        return Ok(());
    }
    let why = String::from_utf8_lossy(if done.stderr.is_empty() { &done.stdout } else { &done.stderr });
    Err(format!("Claude Code did not do this:\n  {}\n{}", by_hand(), why.trim()))
}

/// Where the `claude` command is. A program that was not started from a terminal does not have the
/// folders that a terminal looks in.
fn program() -> Option<PathBuf> {
    let name = if cfg!(windows) { "claude.exe" } else { "claude" };
    let path = std::env::var_os("PATH").unwrap_or_default();
    let home = std::env::home_dir().unwrap_or_default();
    let usual =
        [".local/bin", ".claude/local", ".npm-global/bin", ".bun/bin", ".volta/bin"].map(|f| home.join(f));
    let shared = ["/opt/homebrew/bin", "/usr/local/bin"].map(PathBuf::from);
    let mut all = std::env::split_paths(&path).chain(usual).chain(shared).map(|f| f.join(name));
    let is_program = |f: &PathBuf| f.is_absolute() && f.is_file();
    all.find(is_program).or_else(|| {
        // The user's own shell knows of any other place, such as one for each version of Node.
        let shell = std::env::var_os("SHELL").filter(|s| cfg!(unix) && !s.is_empty())?;
        let mut asked = Command::new(shell);
        asked.args(["-ilc", "command -v claude"]).stdin(Stdio::null()).stderr(Stdio::null());
        let said = asked.output().ok()?.stdout;
        // The shell may greet the user first.
        Some(PathBuf::from(String::from_utf8(said).ok()?.lines().last()?)).filter(is_program)
    })
}

/// The path of this program, by a name that stays the same when it is updated if there is one.
fn this_program() -> Result<PathBuf, String> {
    let this = std::env::current_exe().map_err(|e| e.to_string())?;
    let same = |f: &PathBuf| f.is_absolute() && f.canonicalize().ok() == this.canonicalize().ok();
    let path = std::env::var_os("PATH").unwrap_or_default();
    let known = std::env::split_paths(&path).filter_map(|f| Some(f.join(this.file_name()?))).find(same);
    Ok(known.unwrap_or(this))
}

/// Whether this is the path of a `wax` command of version 2, as far as its name tells.
fn is_wax(program: &str) -> bool {
    let name = program.rsplit(['/', '\\']).next().unwrap_or("");
    name.eq_ignore_ascii_case("wax") || name.eq_ignore_ascii_case("wax.exe")
}

fn word(path: &Path) -> Result<String, String> {
    path.to_str()
        .map(str::to_owned)
        .ok_or_else(|| format!("{} has a name that cannot be written down", path.display()))
}

/// A word the way a shell wants it.
pub fn quoted(word: &str) -> String {
    let plain = |c: char| c.is_ascii_alphanumeric() || "/._-:@=+".contains(c);
    if !word.is_empty() && word.chars().all(plain) {
        return word.to_owned();
    }
    format!("'{}'", word.replace('\'', r"'\''"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn object(v: Value) -> Map<String, Value> {
        let Value::Object(o) = v else { panic!() };
        o
    }
    fn at(folder: &Path, wax: &[&str]) -> ClaudeCode {
        ClaudeCode {
            settings: folder.join("settings.json"),
            servers: folder.join(".claude.json"),
            wax: wax.iter().map(|w| w.to_string()).collect(),
        }
    }

    #[test]
    fn hooks_come_and_go_without_a_trace() {
        let c = at(Path::new("/x"), &["/Applications/My Wax.app/Contents/Helpers/wax"]);
        let all = [
            json!({}),
            json!({"model": "opus", "zebra": 1, "apple": [1.5, null]}),
            json!({"hooks": {}, "model": "opus"}),
            json!({"hooks": {"Stop": [], "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "check"}]}]}}),
            json!({"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}, {"hooks": []}]}}),
            // Wax 1 is not ours to take away.
            json!({"hooks": {"SessionStart": [{"hooks": [{"type": "command", "command": "/usr/local/bin/wax mcp run-hook --host claude --role prime"}]}]}}),
        ];
        for old in all.map(object) {
            let new = c.with_hooks(old.clone()).unwrap();
            assert_eq!(c.with_hooks(new.clone()).unwrap(), new);
            assert_eq!(without_hooks(new.clone()).1, 4);
            // Another copy of Wax takes the place of the first.
            let moved = at(Path::new("/x"), &["/opt/wax", "--store", "/tmp/a store"]);
            let moved = moved.with_hooks(new.clone()).unwrap();
            let text = Value::Object(moved.clone()).to_string();
            assert!(without_hooks(moved.clone()).1 == 4 && !text.contains("My Wax.app"), "{text}");
            if cfg!(not(windows)) {
                let hook = "\"/opt/wax --store '/tmp/a store' hook claude-code || true\"";
                assert_eq!(text.matches(hook).count(), 4, "{text}");
            }
            for with in [new, moved] {
                let without = without_hooks(with).0;
                // An empty list may go, as it means nothing.
                let mut old = old.clone();
                if let Some(Value::Object(h)) = old.get_mut("hooks") {
                    h.retain(|_, g| g != &json!([]));
                    if h.is_empty() {
                        old.shift_remove("hooks");
                    }
                }
                assert_eq!(Value::Object(without).to_string(), Value::Object(old).to_string());
            }
        }
        assert!(c.with_hooks(object(json!({"hooks": []}))).is_err());
        assert!(c.with_hooks(object(json!({"hooks": {"Stop": {}}}))).is_err());
    }

    #[test]
    fn a_shell_reads_each_word_as_it_is() {
        for w in ["/usr/bin/wax", "/a b/it's $HOME/`x`/\"wax\"", "", "--store"] {
            let out = Command::new("sh").arg("-c").arg(format!("printf %s {}", quoted(w))).output();
            // There may be no shell on Windows.
            if let Ok(out) = out {
                assert_eq!(String::from_utf8_lossy(&out.stdout), w);
            }
        }
    }

    #[test]
    fn settings_that_are_not_understood_stay() {
        let dir = tempfile::tempdir().unwrap();
        let c = at(dir.path(), &["/opt/wax"]);
        fs::write(&c.settings, "{ // mine\n}").unwrap();
        assert!(c.change_hooks(|s| c.with_hooks(s)).unwrap_err().contains("nothing was changed"));
        assert_eq!(fs::read_to_string(&c.settings).unwrap(), "{ // mine\n}");
        fs::write(&c.settings, "{\"b\": 1, \"a\": 2}").unwrap();
        c.change_hooks(|s| c.with_hooks(s)).unwrap();
        assert_eq!(c.state().unwrap().hooks, Hooks::Ours);
        // Also if more were added after them.
        c.change_hooks(|mut s| {
            s["hooks"]["Stop"].as_array_mut().unwrap().push(json!({"hooks": []}));
            Ok(s)
        })
        .unwrap();
        assert_eq!(c.state().unwrap().hooks, Hooks::Ours);
        c.change_hooks(|mut s| {
            s["hooks"]["Stop"].as_array_mut().unwrap().pop();
            Ok(s)
        })
        .unwrap();
        assert_eq!(at(dir.path(), &["/opt/new/wax"]).state().unwrap().hooks, Hooks::Old);
        c.change_hooks(|s| Ok(without_hooks(s).0)).unwrap();
        assert_eq!(c.state().unwrap().hooks, Hooks::None);
        assert_eq!(fs::read_to_string(&c.settings).unwrap(), "{\n  \"b\": 1,\n  \"a\": 2\n}\n");
        assert_eq!(fs::read_dir(dir.path()).unwrap().count(), 1);
    }

    #[cfg(unix)]
    #[test]
    fn settings_that_are_a_link_stay_one() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let dir = tempfile::tempdir().unwrap();
        let (real, link) = (dir.path().join("dotfiles.json"), dir.path().join("settings.json"));
        fs::write(&real, "{}").unwrap();
        fs::set_permissions(&real, fs::Permissions::from_mode(0o600)).unwrap();
        symlink(&real, &link).unwrap();
        replace(&link, "{\"a\": 1}").unwrap();
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
        assert_eq!(fs::read_to_string(&real).unwrap(), "{\"a\": 1}");
        assert_eq!(fs::metadata(&real).unwrap().permissions().mode() & 0o777, 0o600);
    }
}
