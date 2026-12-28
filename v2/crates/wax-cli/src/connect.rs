//! Setting up Claude Code so that it uses Wax: the tools for its agent, and the hooks that save
//! every conversation and begin each with what was said before.
//!
//! The hooks go into its settings, a file that people edit too. Everything that is not from Wax
//! stays there as it is.

use serde_json::{Map, Value, json};
use std::{
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc,
    time::{Duration, SystemTime},
};

type Object = Map<String, Value>;

/// What Claude Code has of Wax.
#[derive(Debug, PartialEq)]
pub struct State {
    /// Claude Code is on this computer.
    pub there: bool,
    pub tools: Tools,
    pub hooks: Hooks,
    /// The user has turned off all hooks, also those of others.
    pub off: bool,
    /// How Wax 1 is at work there besides its tools: one of its hooks, or its plugin.
    pub wax_1: Option<String>,
}
impl State {
    /// Something else that goes by the name of Wax, and would be in the way.
    pub fn other(&self) -> Option<&str> {
        match &self.tools {
            Tools::Other(o) => Some(o),
            _ => self.wax_1.as_deref(),
        }
    }
}
#[derive(Debug, PartialEq)]
pub enum Tools {
    None,
    Ours,
    /// Those of a program or for a store that is somewhere else.
    Old,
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
    ("SessionStart", Some("startup|clear"), false, 5),
    ("UserPromptSubmit", None, false, 5),
    ("Stop", None, true, 120),
    ("SessionEnd", None, false, 3),
];
/// The end of each command, by which Wax knows its own. After it is when Claude Code was connected,
/// in milliseconds since 1970, because nobody asked to save what was said before that.
const HOOK: &str = " hook claude-code --since ";
/// What the hooks of Wax 1 have in them, and what its plugin is called.
const WAX_1: &str = " mcp run-hook --host claude --role ";
const PLUGIN: &str = "wax@wax-plugins";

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
        let tools = match self.server()? {
            None => Tools::None,
            Some(s) => {
                let args = s["args"].as_array().into_iter().flatten();
                let words: Vec<&str> =
                    [&s["command"]].into_iter().chain(args).filter_map(Value::as_str).collect();
                match words == self.own_server() {
                    true => Tools::Ours,
                    false if words.last() == Some(&"mcp") && is_wax(words[0]) => Tools::Old,
                    false if words.is_empty() => Tools::Other(s["url"].as_str().unwrap_or("?").to_owned()),
                    false => Tools::Other(words.join(" ")),
                }
            }
        };
        let settings = read(&self.settings)?.map(|s| s.0).unwrap_or_default();
        let found = without_hooks(settings.clone()).1;
        let hooks = match &found[..] {
            [] => Hooks::None,
            all if all.len() == MOMENTS.len() && self.has_hooks(&settings, since(&all[0])) => Hooks::Ours,
            _ => Hooks::Old,
        };
        let there = self.settings.parent().is_some_and(Path::is_dir) || program().is_some();
        let off = settings.get("disableAllHooks") == Some(&Value::Bool(true));
        let plugin = settings.get("enabledPlugins").is_some_and(|p| p[PLUGIN] == true);
        let wax_1 = shared(&settings, WAX_1).or_else(|| without_wax_1(settings).1.into_iter().next());
        let wax_1 = wax_1.or_else(|| plugin.then(|| format!("the plugin {PLUGIN}")));
        Ok(State { there, tools, hooks, off, wax_1 })
    }

    /// Sets up both. What else goes by the name of Wax is only replaced if `replace` says so.
    pub fn connect(&self, replace: bool) -> Result<(), String> {
        let state = self.state()?;
        if let (Some(other), false) = (state.other(), replace) {
            return Err(format!(
                "Claude Code already uses something else called wax:\n  {other}\nTo use this one instead, add --replace."
            ));
        }
        let now =
            SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64);
        let add_hooks = |settings: Object| {
            alone(&settings, &[HOOK, WAX_1])?;
            // If only the program was moved, go on where it was.
            let old = without_hooks(settings.clone()).1;
            let quote = |w: &String| if cfg!(windows) { w.clone() } else { quoted(w) };
            let store: Vec<String> = self.wax[1..].iter().map(quote).collect();
            let same = |o: &&String| match &store[..] {
                [] => !o.contains(" --store "),
                store => o.contains(&format!(" {}{HOOK}", store.join(" "))),
            };
            self.with_hooks(without_wax_1(settings).0, old.iter().find(same).map_or(now, |o| since(o)))
        };
        // Whatever stands in the way of the second step should do so before the first.
        add_hooks(read(&self.settings)?.map(|s| s.0).unwrap_or_default())?;
        if state.tools != Tools::Ours {
            let old = self.server()?;
            if old.is_some() {
                claude(&["mcp", "remove", "--scope", "user", "wax"])?;
            }
            let mut add = vec!["mcp", "add", "--scope", "user", "wax", "--"];
            add.extend(self.own_server());
            if let Err(e) = claude(&add) {
                if let Some(old) = old {
                    claude(&["mcp", "add-json", "--scope", "user", "wax", &old.to_string()])?;
                }
                return Err(e);
            }
        }
        if state.hooks != Hooks::Ours || state.wax_1.is_some() {
            self.change_hooks(add_hooks)?;
        }
        if self.state()?.wax_1.is_some() {
            claude(&["plugin", "disable", PLUGIN])?;
        }
        Ok(())
    }

    /// Takes both away again, also those of another copy of this program, but nothing else that goes
    /// by the name of Wax.
    pub fn disconnect(&self) -> Result<(), String> {
        self.change_hooks(|s| Ok(without_hooks(s).0))?;
        if matches!(self.state()?.tools, Tools::Ours | Tools::Old) {
            claude(&["mcp", "remove", "--scope", "user", "wax"])?;
        }
        alone(&read(&self.settings)?.unwrap_or_default().0, &[HOOK])
    }

    /// The server that Claude Code has by the name of Wax.
    fn server(&self) -> Result<Option<Value>, String> {
        Ok(read(&self.servers)?.and_then(|s| s.0.get("mcpServers")?.get("wax").cloned()))
    }
    fn own_server(&self) -> Vec<&str> {
        self.wax.iter().map(String::as_str).chain(["mcp"]).collect()
    }

    fn with_hooks(&self, settings: Object, since: i64) -> Result<Object, String> {
        let odd = || format!("the hooks in {} are not what Claude Code expects", self.settings.display());
        let mut settings = without_hooks(settings).0;
        // Nothing may also be written as null.
        fn at<'a>(all: &'a mut Object, name: &str, empty: Value) -> &'a mut Value {
            let there = all.entry(name).or_insert(Value::Null);
            if there.is_null() {
                *there = empty;
            }
            there
        }
        let hooks = at(&mut settings, "hooks", json!({})).as_object_mut().ok_or_else(odd)?;
        for (moment, kind, on_the_side, seconds) in MOMENTS {
            let mut hook = json!({"type": "command", "command": self.hook(since), "timeout": seconds});
            if cfg!(windows) {
                // There it is not known which shell runs a command, so do without one.
                hook["command"] = self.wax[0].clone().into();
                let whole = format!("{HOOK}{since}");
                let words = whole.split_whitespace();
                hook["args"] = self.wax[1..].iter().map(String::as_str).chain(words).collect();
            }
            if on_the_side {
                hook["async"] = true.into();
            }
            let mut group = json!({ "hooks": [hook] });
            if let Some(kind) = kind {
                group["matcher"] = kind.into();
            }
            at(hooks, moment, json!([])).as_array_mut().ok_or_else(odd)?.push(group);
        }
        Ok(settings)
    }

    /// Whether all are there the way they should be, among whatever else there is.
    fn has_hooks(&self, settings: &Object, since: i64) -> bool {
        let own = self.with_hooks(Map::new(), since).unwrap_or_default();
        MOMENTS.iter().all(|(moment, ..)| {
            let there = settings.get("hooks").and_then(|h| h[moment].as_array());
            there.is_some_and(|all| all.contains(&own["hooks"][moment][0]))
        })
    }

    /// What a shell should run. If Wax is no longer there, or is too old to know what to do,
    /// Claude Code must not take that for an objection.
    fn hook(&self, since: i64) -> String {
        let words: Vec<String> = self.wax.iter().map(|w| quoted(w)).collect();
        format!("{}{HOOK}{since} || true", words.join(" "))
    }

    fn change_hooks(&self, change: impl Fn(Object) -> Result<Object, String>) -> Result<(), String> {
        // Claude Code may change them at the same time.
        for _ in 0..5 {
            let (old, was) = read(&self.settings)?.unwrap_or_default();
            let new = change(old.clone())?;
            if new == old {
                return Ok(());
            }
            // A few are too long for a program to keep all of them, and then the user would lose something.
            if !same_numbers(&was, &Value::Object(old).to_string()) {
                return Err(format!(
                    "{} has a number or a name in it that would not stay the same, so nothing was changed",
                    self.settings.display()
                ));
            }
            let text = serde_json::to_string_pretty(&new).map_err(|e| e.to_string())? + "\n";
            let trouble = |e: std::io::Error| format!("{}: {e}", self.settings.display());
            if replace(&self.settings, &was, &text).map_err(trouble)? {
                return Ok(());
            }
        }
        Err(format!("{} keeps changing, so nothing was changed. Try again.", self.settings.display()))
    }
}

/// When Claude Code was connected, by one of the commands of Wax.
fn since(hook: &str) -> i64 {
    let end = hook.rsplit(HOOK).next().unwrap_or("");
    end.trim_end_matches(" || true").parse().unwrap_or(0)
}

/// Settings without the hooks of Wax. Also returns their commands.
fn without_hooks(settings: Object) -> (Object, Vec<String>) {
    without(settings, |words| {
        let words = if words.get(1).is_some_and(|w| w == "--store") { words.get(2..) } else { Some(words) };
        matches!(words, Some([_, a, b, c, since]) if [a, b, c] == ["hook", "claude-code", "--since"]
            && !since.is_empty() && since.bytes().all(|b| b.is_ascii_digit()))
    })
}
/// The same for those of Wax 1.
fn without_wax_1(settings: Object) -> (Object, Vec<String>) {
    let begins: Vec<&str> = WAX_1.split_whitespace().collect();
    without(settings, |words| words.get(1..=begins.len()).is_some_and(|w| w == begins))
}

/// An error if a command of the user does something with Wax and something else too. Only the user
/// knows what should be left of it.
fn alone(settings: &Object, marks: &[&str]) -> Result<(), String> {
    match marks.iter().find_map(|m| shared(settings, m)) {
        Some(hook) => Err(format!(
            "one of the hooks of Claude Code runs Wax together with something else, so take Wax out of it by hand:\n  {hook}"
        )),
        None => Ok(()),
    }
}
/// The first command with this in it that is not one of ours or of Wax 1.
fn shared(settings: &Object, mark: &str) -> Option<String> {
    let rest = without_wax_1(without_hooks(settings.clone()).0).0;
    let groups = rest.get("hooks")?.as_object()?.values().filter_map(Value::as_array).flatten();
    let mut hooks = groups.filter_map(|g| g["hooks"].as_array()).flatten().map(text);
    hooks.find(|t| t.contains(mark))
}

/// What a hook runs, with everything that is said to it.
fn text(hook: &Value) -> String {
    let args = hook["args"].as_array().into_iter().flatten();
    let words: Vec<&str> = [&hook["command"]].into_iter().chain(args).filter_map(Value::as_str).collect();
    words.join(" ")
}

/// The same in words, if it runs a single program and nothing else.
fn words(hook: &Value) -> Option<Vec<String>> {
    let command = hook["command"].as_str()?;
    if let Some(args) = hook["args"].as_array() {
        return [&hook["command"]].into_iter().chain(args).map(|w| w.as_str().map(str::to_owned)).collect();
    }
    let command = command.trim();
    let mut rest = command.strip_suffix("|| true").unwrap_or(command).chars().peekable();
    let mut words = Vec::new();
    while rest.peek().is_some() {
        let mut word = String::new();
        let mut quote = None;
        while let Some(c) = rest.next_if(|c| quote.is_some() || !c.is_ascii_whitespace() || *c == '\n') {
            match (quote, c) {
                (Some(q), c) if c == q => quote = None,
                (Some('\''), c) => word.push(c),
                (None, '\'' | '"') => quote = Some(c),
                (_, '\\') if cfg!(not(windows)) => {
                    let next = rest.next()?;
                    if quote.is_some() && !"$`\"\\".contains(next) {
                        word.push(c);
                    }
                    word.push(next);
                }
                (_, '`') | (None, ';' | '&' | '|' | '<' | '>' | '(' | ')' | '\n') => return None,
                (_, '$') if rest.peek() == Some(&'(') => return None,
                _ => word.push(c),
            }
        }
        if quote.is_some() {
            return None;
        }
        words.push(word);
        while rest.next_if(|c| c.is_ascii_whitespace() && *c != '\n').is_some() {}
    }
    Some(words)
}

/// Settings without some of the hooks, and without what is then empty because of that. Also returns
/// the commands of those hooks.
fn without(mut settings: Object, which: impl Fn(&[String]) -> bool) -> (Object, Vec<String>) {
    let own = |hook: &Value| words(hook).filter(|w| which(w)).map(|_| text(hook));
    let mut gone = Vec::new();
    let Some(Value::Object(hooks)) = settings.get_mut("hooks") else { return (settings, gone) };
    hooks.retain(|_, groups| {
        let Value::Array(groups) = groups else { return true };
        let before = groups.len();
        groups.retain_mut(|group| {
            let Some(Value::Array(all)) = group.get_mut("hooks") else { return true };
            let before = all.len();
            all.retain(|h| own(h).map(|h| gone.push(h)).is_none());
            all.len() == before || !all.is_empty()
        });
        groups.len() == before || !groups.is_empty()
    });
    if !gone.is_empty() && hooks.is_empty() {
        settings.shift_remove("hooks");
    }
    (settings, gone)
}

/// Reads a file with an object in JSON, and returns its text too. `None` if there is no such file.
fn read(file: &Path) -> Result<Option<(Object, String)>, String> {
    let wrong = |why: String| format!("{} cannot be read, so nothing was changed: {why}", file.display());
    let text = match fs::read_to_string(file) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(wrong(e.to_string())),
    };
    let bare = text.trim_start_matches('\u{feff}').trim();
    if bare.is_empty() {
        return Ok(Some((Map::new(), text)));
    }
    let all = serde_json::from_str(bare).map_err(|e| wrong(e.to_string()))?;
    Ok(Some((all, text)))
}

/// Whether two texts in JSON have the same numbers in them, however those are written.
fn same_numbers(a: &str, b: &str) -> bool {
    let (a, b) = (numbers(a), numbers(b));
    let same = |(a, b): (&&str, &&str)| {
        a == b || a.contains(['.', 'e', 'E']) && a.parse::<f64>().ok() == b.parse::<f64>().ok()
    };
    a.len() == b.len() && a.iter().zip(&b).all(same)
}

/// The numbers in a text in JSON, as they are written.
fn numbers(json: &str) -> Vec<&str> {
    let (mut all, mut rest) = (Vec::new(), json);
    while let Some(at) = rest.find(|c: char| c == '"' || c == '-' || c.is_ascii_digit()) {
        rest = &rest[at..];
        if let Some(string) = rest.strip_prefix('"') {
            let mut escaped = false;
            let end = string.find(|c| {
                let ends = c == '"' && !escaped;
                escaped = c == '\\' && !escaped;
                ends
            });
            rest = end.map_or("", |e| &string[e + 1..]);
        } else {
            let end = rest.find(|c: char| !c.is_ascii_alphanumeric() && !"+-.".contains(c));
            let (number, after) = rest.split_at(end.unwrap_or(rest.len()));
            all.push(number);
            rest = after;
        }
    }
    all
}

/// Puts a new text in a file, all of it or nothing, if it still says what it `was`. Returns whether
/// it did.
fn replace(file: &Path, was: &str, text: &str) -> std::io::Result<bool> {
    // Some keep their settings elsewhere, with a link to them here. Perhaps nothing is there yet.
    let mut file = file.to_owned();
    for _ in 0..40 {
        let Ok(to) = fs::read_link(&file) else { break };
        file = file.parent().unwrap_or(Path::new("")).join(to);
    }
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
        let same = match fs::read_to_string(&file) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => was.is_empty(),
            now => now? == was,
        };
        if same { fs::rename(&new, &file) } else { fs::remove_file(&new) }.map(|()| same)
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
        // It may greet the user first.
        asked.args(["-ilc", "echo wax:; command -v claude"]).stdin(Stdio::null()).stderr(Stdio::null());
        let mut asked = asked.stdout(Stdio::piped()).spawn().ok()?;
        let mut said = asked.stdout.take()?;
        let (send, whole) = mpsc::channel();
        std::thread::spawn(move || {
            let mut text = String::new();
            let _ = said.read_to_string(&mut text);
            let _ = send.send(text);
        });
        // Some have a shell that asks something, or that takes very long to start.
        let said = whole.recv_timeout(Duration::from_secs(5));
        let _ = asked.kill();
        let _ = asked.wait();
        let said = said.ok()?;
        let mut lines = said.lines().skip_while(|l| l.trim_end() != "wax:").skip(1);
        Some(PathBuf::from(lines.next()?)).filter(is_program)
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

    fn object(v: Value) -> Object {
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
            let new = c.with_hooks(old.clone(), 7).unwrap();
            assert_eq!(c.with_hooks(new.clone(), 7).unwrap(), new);
            assert_eq!(without_hooks(new.clone()).1.iter().map(|h| since(h)).collect::<Vec<_>>(), [7; 4]);
            // Another copy of Wax takes the place of the first.
            let moved = at(Path::new("/x"), &["/opt/wax", "--store", "/tmp/a store"]);
            let moved = moved.with_hooks(new.clone(), 9).unwrap();
            let text = Value::Object(moved.clone()).to_string();
            assert!(without_hooks(moved.clone()).1.len() == 4 && !text.contains("My Wax.app"), "{text}");
            if cfg!(not(windows)) {
                let hook = "\"/opt/wax --store '/tmp/a store' hook claude-code --since 9 || true\"";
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
        // Unless the user wants it replaced.
        let both = json!({"hooks": {"Stop": [
            {"hooks": [{"type": "command", "command": "'/a b/wax' mcp run-hook --host claude --role capture --wax-hook 1"}]},
            {"hooks": [{"type": "command", "command": "say done"}]}]}});
        let (rest, gone) = without_wax_1(object(both));
        assert_eq!(
            rest,
            object(json!({"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}))
        );
        assert_eq!(gone.len(), 1);
        // Unless something else is in the same command.
        for (mark, command) in [
            (HOOK, "/opt/wax hook claude-code --since 7; say done"),
            (HOOK, "say done && /opt/wax hook claude-code --since 7 || true"),
            (HOOK, "nice /opt/wax hook claude-code --since 7"),
            (HOOK, "echo \"$(date)\" hook claude-code --since 7"),
            (WAX_1, "/x/wax-cli mcp run-hook --host claude --role prime | tee log"),
            (WAX_1, "/x/wax-cli mcp run-hook --host claude --role prime\nsay done"),
        ] {
            let own =
                object(json!({"hooks": {"Stop": [{"hooks": [{"type": "command", "command": command}]}]}}));
            assert_eq!(without_hooks(without_wax_1(own.clone()).0), (own.clone(), vec![]), "{command}");
            assert_eq!(shared(&own, mark).as_deref(), Some(command));
            assert!(alone(&own, &[HOOK, WAX_1]).unwrap_err().contains(command));
        }
        let nothing = c.with_hooks(object(json!({"hooks": null})), 7).unwrap();
        assert_eq!(nothing, c.with_hooks(object(json!({"hooks": {"Stop": null}})), 7).unwrap());
        assert!(c.with_hooks(object(json!({"hooks": []})), 7).is_err());
        assert!(c.with_hooks(object(json!({"hooks": {"Stop": {}}})), 7).is_err());
    }

    #[test]
    fn commands_in_words() {
        let split = |c: &str| words(&json!({ "command": c }));
        let is = |c: &str, w: &[&str]| assert_eq!(split(c).unwrap(), w, "{c}");
        is("  /opt/wax  hook ", &["/opt/wax", "hook"]);
        is("'/a b/wax' --store \"/c d\" hook || true", &["/a b/wax", "--store", "/c d", "hook"]);
        is("a'b c'\"d\"e '' ';'", &["ab cde", "", ";"]);
        is("\"$HOME/wax\" hook", &["$HOME/wax", "hook"]);
        if cfg!(not(windows)) {
            is(r#"a\ b "\a\"\\""#, &["a b", r#"\a"\"#]);
        }
        is("", &[]);
        for no in ["a;b", "a & b", "a || b", "a >b", "`a`", "\"`a`\"", "$(a)", "a\nb", "a 'b", "(a)"] {
            assert_eq!(split(no), None, "{no}");
        }
    }

    #[test]
    fn a_shell_reads_each_word_as_it_is() {
        for w in ["/usr/bin/wax", "/a b/it's $HOME/`x`/\"wax\"", "", "--store"] {
            let out = Command::new("sh").arg("-c").arg(format!("printf %s {}", quoted(w))).output();
            // There may be no shell on Windows.
            if let Ok(out) = out {
                assert_eq!(String::from_utf8_lossy(&out.stdout), w);
            }
            if cfg!(not(windows)) {
                assert_eq!(words(&json!({"command": quoted(w)})).unwrap(), [w]);
            }
        }
    }

    #[test]
    fn settings_that_are_not_understood_stay() {
        let dir = tempfile::tempdir().unwrap();
        let c = at(dir.path(), &["/opt/wax"]);
        fs::write(&c.settings, "{ // mine\n}").unwrap();
        assert!(c.change_hooks(|s| c.with_hooks(s, 7)).unwrap_err().contains("nothing was changed"));
        assert_eq!(fs::read_to_string(&c.settings).unwrap(), "{ // mine\n}");
        for odd in ["{\"a\": 12345678901234567890123}", "{\"a\": 1, \"a\": 2}"] {
            fs::write(&c.settings, odd).unwrap();
            assert!(c.change_hooks(|s| c.with_hooks(s, 7)).unwrap_err().contains("nothing was changed"));
            assert_eq!(fs::read_to_string(&c.settings).unwrap(), odd);
        }
        fs::write(&c.settings, "{\"b\": 1, \"a\": 2.50}").unwrap();
        c.change_hooks(|s| c.with_hooks(s, 7)).unwrap();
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
        assert_eq!(fs::read_to_string(&c.settings).unwrap(), "{\n  \"b\": 1,\n  \"a\": 2.5\n}\n");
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
        assert!(!replace(&link, "{ }", "{\"a\": 1}").unwrap());
        assert!(replace(&link, "{}", "{\"a\": 1}").unwrap());
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink());
        assert_eq!(fs::read_to_string(&real).unwrap(), "{\"a\": 1}");
        assert_eq!(fs::metadata(&real).unwrap().permissions().mode() & 0o777, 0o600);
        // Also if there is nothing where it leads yet.
        fs::remove_file(&real).unwrap();
        assert!(replace(&link, "", "{}").unwrap());
        assert!(fs::symlink_metadata(&link).unwrap().is_symlink() && real.exists());
    }
}
