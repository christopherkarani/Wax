//! Setting up Claude Code and Codex so that they use Wax: the tools for the agent, and the hooks that
//! save every conversation and begin each with what was said before.
//!
//! The hooks go into a file that people edit too. Everything in it that is not from Wax stays there
//! as it is.

use clap::ValueEnum;
use serde_json::{Map, Value, json};
use sha2::{Digest, Sha256};
use std::{
    fs,
    io::{Read, Write},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::mpsc,
    time::{Duration, SystemTime},
};

type Object = Map<String, Value>;

/// What Wax can be set up for.
#[derive(Clone, Copy, Debug, PartialEq, Eq, ValueEnum)]
pub enum Agent {
    ClaudeCode,
    Codex,
}
impl Agent {
    pub const ALL: [Self; 2] = [Self::ClaudeCode, Self::Codex];

    pub fn name(self) -> &'static str {
        match self {
            Self::ClaudeCode => "Claude Code",
            Self::Codex => "Codex",
        }
    }
    /// What the commands of Wax call it.
    pub fn id(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude-code",
            Self::Codex => "codex",
        }
    }
    /// The name of its own command.
    fn program(self) -> &'static str {
        match self {
            Self::ClaudeCode => "claude",
            Self::Codex => "codex",
        }
    }
    /// Where the user has it keep everything, if that is not the usual folder.
    fn moved(self) -> Option<PathBuf> {
        let name = match self {
            Self::ClaudeCode => "CLAUDE_CONFIG_DIR",
            Self::Codex => "CODEX_HOME",
        };
        std::env::var_os(name).filter(|d| !d.is_empty()).map(PathBuf::from)
    }
    fn folder(self) -> Result<PathBuf, String> {
        let usual = match self {
            Self::ClaudeCode => ".claude",
            Self::Codex => ".codex",
        };
        self.moved().map_or_else(|| Ok(home()?.join(usual)), Ok)
    }
    /// Where it keeps its conversations.
    pub fn conversations(self) -> Result<PathBuf, String> {
        Ok(match self {
            Self::ClaudeCode => self.folder()?.join("projects"),
            // Some are in one folder there, and some in another.
            Self::Codex => self.folder()?,
        })
    }
    /// The moments at which it runs `wax hook`: what sort of them, whether it goes on in the
    /// meantime, and after how many seconds it gives up.
    fn moments(self) -> &'static [(&'static str, Option<&'static str>, bool, u32)] {
        // Not when a conversation goes on, because then the agent has it all in front of it.
        const BEGINS: (&str, Option<&str>, bool, u32) =
            ("SessionStart", Some("startup|clear|compact"), false, 5);
        const ASKED: (&str, Option<&str>, bool, u32) = ("UserPromptSubmit", None, false, 5);
        const ANSWERED: (&str, Option<&str>, bool, u32) = ("Stop", None, true, 120);
        match self {
            Self::ClaudeCode => &[BEGINS, ASKED, ANSWERED, ("SessionEnd", None, false, 3)],
            Self::Codex => &[BEGINS, ASKED, ANSWERED],
        }
    }
    /// By what Wax knows its own hooks. After it is when the agent was connected, in milliseconds
    /// since 1970, because nobody asked to save what was said before that.
    fn hook(self) -> String {
        format!(" hook {} --since ", self.id())
    }
}

/// What an agent has of Wax.
#[derive(Debug, PartialEq)]
pub struct State {
    /// The agent is on this computer.
    pub there: bool,
    pub tools: Tools,
    pub hooks: Hooks,
    /// The user has turned off all hooks, also those of others.
    pub off: bool,
    /// The user has not said yet that the agent may run them.
    pub asks: bool,
    /// The user has hooks in another file too, and the agent complains about that at each start.
    pub complains: bool,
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

/// An agent on this computer, and the store that it should use.
pub struct Setup {
    agent: Agent,
    /// The file with its hooks, and the one with its servers.
    hooks: PathBuf,
    servers: PathBuf,
    /// The words that start this program for the store in use.
    wax: Vec<String>,
}

/// What the hooks of Wax 1 have in them, and what its plugin for Claude Code is called.
const WAX_1: &str = " mcp run-hook --host ";
const PLUGIN: &str = "wax@wax-plugins";
/// The first version of Codex that goes on while a hook runs. Others leave such hooks out.
const CODEX: [u32; 2] = [0, 148];

impl Setup {
    /// For the store in this folder, or the usual one.
    pub fn new(agent: Agent, store: Option<&Path>) -> Result<Self, String> {
        let folder = agent.folder()?;
        let (hooks, servers) = match agent {
            // Its servers are in there only if the user has moved it.
            Agent::ClaudeCode => {
                (folder.join("settings.json"), agent.moved().map_or_else(home, Ok)?.join(".claude.json"))
            }
            Agent::Codex => (folder.join("hooks.json"), folder.join("config.toml")),
        };
        let mut wax = vec![word(&this_program()?)?];
        if let Some(store) = store {
            // Without a separator at its end, which on Windows would say something about a quote after it.
            let whole: PathBuf =
                std::path::absolute(store).map_err(|e| e.to_string())?.components().collect();
            wax.extend(["--store".into(), word(&whole)?]);
        }
        Ok(Self { agent, hooks, servers, wax })
    }

    pub fn state(&self) -> Result<State, String> {
        let config = self.config()?;
        let tools = match Self::server(&config) {
            None => Tools::None,
            Some(s) if s["enabled"] == false => Tools::None,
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
        let settings = read(&self.hooks)?.map(|s| s.0).unwrap_or_default();
        let found = self.without_hooks(settings.clone()).1;
        let hooks = match &found[..] {
            [] => Hooks::None,
            all if all.len() == self.agent.moments().len() && self.has_hooks(&settings, since(&all[0])) => {
                Hooks::Ours
            }
            _ => Hooks::Old,
        };
        let there = self.hooks.parent().is_some_and(Path::is_dir) || usual_program(self.agent).is_some();
        let (off, asks, complains) = match self.agent {
            Agent::ClaudeCode => (settings.get("disableAllHooks") == Some(&Value::Bool(true)), false, false),
            Agent::Codex => {
                // The second is what it was called before.
                let off = ["hooks", "codex_hooks"].iter().any(|h| config["features"][h] == false);
                let asks = hooks != Hooks::None && !self.is_trusted(&settings, &config);
                let others = config["hooks"].as_object().is_some_and(|h| h.keys().any(|k| k != "state"));
                (off, asks, others && hooks != Hooks::None)
            }
        };
        let plugin = settings.get("enabledPlugins").is_some_and(|p| p[PLUGIN] == true);
        let of_wax_1 = || self.without_wax_1(settings.clone()).1.first().map(text);
        let wax_1 = self.shared(&settings, WAX_1).or_else(of_wax_1);
        let wax_1 = wax_1.or_else(|| plugin.then(|| format!("the plugin {PLUGIN}")));
        Ok(State { there, tools, hooks, off, asks, complains, wax_1 })
    }

    /// Sets up both. What else goes by the name of Wax is only replaced if `replace` says so.
    pub fn connect(&self, replace: bool) -> Result<(), String> {
        if is_borrowed(Path::new(&self.wax[0])) {
            return Err("this copy of Wax was only fetched to run once, and will be deleted. Install it first, with \
                        \"npm install --global\" or \"uv tool install\" and the same package, and connect that one."
                .into());
        }
        // In quotes too, PowerShell and cmd put something else in the place of what these begin.
        if cfg!(windows)
            && let Some(word) = self.wax.iter().find(|w| w.contains(['$', '`', '%']))
        {
            return Err(format!(
                "{word} has a $, a ` or a % in it, which Windows does not leave as it is. Give it another name."
            ));
        }
        let state = self.state()?;
        let name = self.agent.name();
        if let (Some(other), false) = (state.other(), replace) {
            return Err(format!(
                "{name} already uses something else called wax:\n  {other}\nTo use this one instead, add --replace."
            ));
        }
        if self.agent == Agent::Codex {
            let version = self.run(&["--version"])?;
            if number(&version).is_some_and(|v| v < CODEX) {
                return Err(format!(
                    "this needs Codex {}.{} or later, and here is {}. Update it first.",
                    CODEX[0],
                    CODEX[1],
                    version.trim()
                ));
            }
        }
        let now =
            SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64);
        let add_hooks = |settings: Object| {
            self.alone(&settings, true)?;
            // If only the program was moved, go on where it was.
            let old = self.without_hooks(settings.clone()).1;
            let same = |hook: &&Value| words(hook).is_some_and(|w| w[1..w.len() - 4] == self.wax[1..]);
            self.with_hooks(self.without_wax_1(settings).0, old.iter().find(same).map_or(now, since))
        };
        // Whatever stands in the way of the second step should do so before the first.
        add_hooks(read(&self.hooks)?.map(|s| s.0).unwrap_or_default())?;
        if state.tools != Tools::Ours {
            self.add_server()?;
        }
        if state.hooks != Hooks::Ours || state.wax_1.is_some() {
            self.change_hooks(add_hooks)?;
        }
        if self.agent == Agent::ClaudeCode && self.state()?.wax_1.is_some() {
            self.run(&["plugin", "disable", PLUGIN])?;
        }
        Ok(())
    }

    /// Takes both away again, also those of another copy of this program, but nothing else that goes
    /// by the name of Wax.
    pub fn disconnect(&self) -> Result<(), String> {
        self.change_hooks(|s| Ok(self.without_hooks(s).0))?;
        if matches!(self.state()?.tools, Tools::Ours | Tools::Old) {
            self.run(match self.agent {
                Agent::ClaudeCode => &["mcp", "remove", "--scope", "user", "wax"],
                Agent::Codex => &["mcp", "remove", "wax"],
            })?;
        }
        self.alone(&read(&self.hooks)?.unwrap_or_default().0, false)
    }

    fn add_server(&self) -> Result<(), String> {
        let mut add = match self.agent {
            Agent::ClaudeCode => vec!["mcp", "add", "--scope", "user", "wax", "--"],
            // This one takes the place of the old one by itself.
            Agent::Codex => vec!["mcp", "add", "wax", "--"],
        };
        add.extend(self.own_server());
        let old = Self::server(&self.config()?).filter(|_| self.agent == Agent::ClaudeCode);
        if old.is_some() {
            self.run(&["mcp", "remove", "--scope", "user", "wax"])?;
        }
        if let Err(e) = self.run(&add) {
            if let Some(old) = old {
                self.run(&["mcp", "add-json", "--scope", "user", "wax", &old.to_string()])?;
            }
            return Err(e);
        }
        Ok(())
    }

    /// The file with the servers.
    fn config(&self) -> Result<Value, String> {
        match self.agent {
            Agent::ClaudeCode => Ok(read(&self.servers)?.map_or(Value::Null, |s| Value::Object(s.0))),
            Agent::Codex => {
                let wrong = |why: String| unreadable(&self.servers, &why);
                let text = match fs::read_to_string(&self.servers) {
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Value::Null),
                    text => text.map_err(|e| wrong(e.to_string()))?,
                };
                toml::from_str(&text).map_err(|e| wrong(e.to_string()))
            }
        }
    }
    /// The server that the agent has by the name of Wax.
    fn server(config: &Value) -> Option<Value> {
        let all = config.get("mcpServers").or_else(|| config.get("mcp_servers"));
        all?.get("wax").cloned()
    }
    fn own_server(&self) -> Vec<&str> {
        self.wax.iter().map(String::as_str).chain(["mcp"]).collect()
    }

    fn with_hooks(&self, settings: Object, since: i64) -> Result<Object, String> {
        let odd =
            || format!("the hooks in {} are not what {} expects", self.hooks.display(), self.agent.name());
        let mut settings = self.without_hooks(settings).0;
        // Nothing may also be written as null.
        fn at<'a>(all: &'a mut Object, name: &str, empty: Value) -> &'a mut Value {
            let there = all.entry(name).or_insert(Value::Null);
            if there.is_null() {
                *there = empty;
            }
            there
        }
        let hooks = at(&mut settings, "hooks", json!({})).as_object_mut().ok_or_else(odd)?;
        for (moment, kind, on_the_side, seconds) in self.agent.moments() {
            let mut hook = json!({"type": "command", "command": self.hook(since), "timeout": seconds});
            if cfg!(windows) && self.agent == Agent::ClaudeCode {
                // There it is not known which shell runs a command, so do without one.
                hook["command"] = self.wax[0].clone().into();
                let whole = format!("{}{since}", self.agent.hook());
                let words = whole.split_whitespace();
                hook["args"] = self.wax[1..].iter().map(String::as_str).chain(words).collect();
            }
            if *on_the_side {
                hook["async"] = true.into();
            }
            let mut group = json!({ "hooks": [hook] });
            if let Some(kind) = kind {
                group["matcher"] = (*kind).into();
            }
            let groups = at(hooks, moment, json!([])).as_array_mut().ok_or_else(odd)?;
            match groups.iter_mut().find(|g| self.agent == Agent::Codex && **g == nothing()) {
                Some(place) => *place = group,
                None => groups.push(group),
            }
        }
        Ok(settings)
    }

    /// Whether all are there the way they should be, among whatever else there is.
    fn has_hooks(&self, settings: &Object, since: i64) -> bool {
        let own = self.with_hooks(Map::new(), since).unwrap_or_default();
        self.agent.moments().iter().all(|(moment, ..)| {
            let there = settings.get("hooks").and_then(|h| h[moment].as_array());
            there.is_some_and(|all| all.contains(&own["hooks"][moment][0]))
        })
    }

    /// Settings without the hooks of Wax. Also returns those.
    fn without_hooks(&self, settings: Object) -> (Object, Vec<Value>) {
        // Codex knows which hooks the user trusts by their places.
        without(settings, is_ours, self.agent == Agent::Codex)
    }
    /// The same for those of Wax 1.
    fn without_wax_1(&self, settings: Object) -> (Object, Vec<Value>) {
        let begins: Vec<&str> = WAX_1.split_whitespace().collect();
        let is_old = |hook: &Value| {
            words(hook).is_some_and(|words| words.get(1..=begins.len()).is_some_and(|w| w == begins))
        };
        without(settings, is_old, self.agent == Agent::Codex)
    }
    /// The first command with this in it that is not one of ours or of Wax 1.
    fn shared(&self, settings: &Object, mark: &str) -> Option<String> {
        let rest = self.without_wax_1(self.without_hooks(settings.clone()).0).0;
        let groups = rest.get("hooks")?.as_object()?.values().filter_map(Value::as_array).flatten();
        let mut hooks = groups.filter_map(|g| g["hooks"].as_array()).flatten().map(text);
        hooks.find(|t| t.contains(mark))
    }

    /// Whether the user has told Codex that it may run the hooks of Wax. It keeps that by where they
    /// are, such as `/me/.codex/hooks.json:session_start:0:0`, with a checksum of each.
    fn is_trusted(&self, settings: &Object, config: &Value) -> bool {
        let empty = Map::new();
        let known = config["hooks"]["state"].as_object().unwrap_or(&empty);
        let own = self.hooks.canonicalize().ok();
        let is_known = |place: &str, hash: &str| {
            known.iter().any(|(at, s)| {
                let file = at.strip_suffix(place).map(Path::new);
                s["trusted_hash"] == hash
                    && s["enabled"] != false
                    && file.is_some_and(|f| f == self.hooks || own.is_some() && f.canonicalize().ok() == own)
            })
        };
        self.agent.moments().iter().all(|(moment, ..)| {
            // SessionStart is session_start there.
            let mut event = String::new();
            for c in moment.chars() {
                if c.is_ascii_uppercase() && !event.is_empty() {
                    event.push('_');
                }
                event.push(c.to_ascii_lowercase());
            }
            let groups = settings.get("hooks").and_then(|h| h[moment].as_array()).into_iter().flatten();
            groups.enumerate().all(|(i, group)| {
                let hooks = group["hooks"].as_array().into_iter().flatten().enumerate();
                let mut ours = hooks.filter(|(_, h)| is_ours(h));
                ours.all(|(j, h)| is_known(&format!(":{event}:{i}:{j}"), &hash(&event, group, h)))
            })
        })
    }

    /// What a shell should run. If Wax is no longer there, or is too old to know what to do, the
    /// agent must not take that for an objection.
    fn hook(&self, since: i64) -> String {
        let hook = self.agent.hook();
        if cfg!(windows) {
            let words = quoted_on_windows(&self.wax);
            return format!("{}{hook}{since}", words.join(" "));
        }
        let words: Vec<String> = self.wax.iter().map(|w| quoted(w)).collect();
        format!("{}{hook}{since} || true", words.join(" "))
    }

    fn change_hooks(&self, change: impl Fn(Object) -> Result<Object, String>) -> Result<(), String> {
        let file = &self.hooks;
        // The agent may change them at the same time.
        for _ in 0..5 {
            let (old, was) = read(file)?.unwrap_or_default();
            let new = change(old.clone())?;
            if new == old {
                return Ok(());
            }
            // A few are too long for a program to keep all of them, and then the user would lose something.
            if !same_numbers(&was, &Value::Object(old).to_string()) {
                return Err(format!(
                    "{} has a number or a name in it that would not stay the same, so nothing was changed",
                    file.display()
                ));
            }
            // Codex has this file for nothing else.
            let text = match self.agent {
                Agent::Codex if new.is_empty() => String::new(),
                _ => serde_json::to_string_pretty(&new).map_err(|e| e.to_string())? + "\n",
            };
            let trouble = |e: std::io::Error| format!("{}: {e}", file.display());
            if replace(file, &was, &text).map_err(trouble)? {
                return Ok(());
            }
        }
        Err(format!("{} keeps changing, so nothing was changed. Try again.", file.display()))
    }

    /// An error if a command of the user does something with Wax and something else too, and with
    /// Wax 1 if that is to go as well. Only the user knows what should be left of it.
    fn alone(&self, settings: &Object, wax_1: bool) -> Result<(), String> {
        let marks = Agent::ALL.map(Agent::hook);
        let mut marks = marks.iter().map(String::as_str).chain(wax_1.then_some(WAX_1));
        match marks.find_map(|m| self.shared(settings, m)) {
            Some(hook) => Err(format!(
                "one of the hooks of {} runs Wax together with something else, so take Wax out of it by hand:\n  {hook}",
                self.agent.name()
            )),
            None => Ok(()),
        }
    }

    /// Runs the command of the agent itself, which knows how to change a file that it has open.
    /// Returns what it said.
    fn run(&self, args: &[&str]) -> Result<String, String> {
        let (name, command) = (self.agent.name(), self.agent.program());
        let by_hand = || {
            let words: Vec<String> = args.iter().map(|a| quoted(a)).collect();
            format!("{command} {}", words.join(" "))
        };
        let Some(program) = program(self.agent) else {
            return Err(format!(
                "the {command} command was not found. Run this where you use it:\n  {}",
                by_hand()
            ));
        };
        // It may be a script that needs a program from the same folder.
        let path = std::env::var_os("PATH").unwrap_or_default();
        let all = program.parent().map(PathBuf::from).into_iter().chain(std::env::split_paths(&path));
        let path = std::env::join_paths(all).unwrap_or(path);
        let done = Command::new(program).args(args).env("PATH", path).stdin(Stdio::null()).output();
        let done = done.map_err(|e| e.to_string())?;
        let said = String::from_utf8_lossy(&done.stdout);
        if done.status.success() {
            return Ok(said.into_owned());
        }
        let trouble = String::from_utf8_lossy(&done.stderr);
        let why = if trouble.is_empty() { said } else { trouble };
        Err(format!("{name} did not do this:\n  {}\n{}", by_hand(), why.trim()))
    }
}

/// The first two numbers of a version, as in `codex-cli 0.180.0`.
fn number(version: &str) -> Option<[u32; 2]> {
    let mut parts = version.split_whitespace().last()?.split('.');
    Some([parts.next()?.parse().ok()?, parts.next()?.parse().ok()?])
}

/// When an agent was connected, by one of the hooks of Wax.
fn since(hook: &Value) -> i64 {
    words(hook).and_then(|w| w.last()?.parse().ok()).unwrap_or(0)
}

/// Whether a hook runs Wax and nothing else. Codex can take over those of Claude Code, so this does
/// not ask for which agent it is.
fn is_ours(hook: &Value) -> bool {
    let words = words(hook).unwrap_or_default();
    let rest = if words.get(1).is_some_and(|w| w == "--store") { words.get(2..) } else { Some(&words[..]) };
    matches!(rest, Some([_, hook, agent, mark, since]) if hook == "hook" && mark == "--since"
        && Agent::ALL.iter().any(|a| a.id() == agent)
        && !since.is_empty() && since.bytes().all(|b| b.is_ascii_digit()))
}

/// A group without hooks.
fn nothing() -> Value {
    json!({ "hooks": [] })
}

/// The checksum by which Codex knows a hook that the user trusts.
fn hash(event: &str, group: &Value, hook: &Value) -> String {
    // The names are in order, and what is not said is as Codex takes it.
    let on_the_side = hook["async"] == true;
    let (command, seconds) = (&hook["command"], &hook["timeout"]);
    let hook = json!({"async": on_the_side, "command": command, "timeout": seconds, "type": "command"});
    let mut all = json!({"event_name": event, "hooks": [hook]});
    if let Some(matcher) = group.get("matcher") {
        all["matcher"] = matcher.clone();
    }
    let hash = Sha256::digest(all.to_string());
    hash.iter().fold("sha256:".into(), |all, byte| format!("{all}{byte:02x}"))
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
/// those hooks. If `in_place`, the groups after them stay where they are.
fn without(mut settings: Object, which: impl Fn(&Value) -> bool, in_place: bool) -> (Object, Vec<Value>) {
    let mut gone = Vec::new();
    let Some(Value::Object(hooks)) = settings.get_mut("hooks") else { return (settings, gone) };
    hooks.retain(|_, groups| {
        let Value::Array(groups) = groups else { return true };
        let before = groups.len();
        let mut empty = Vec::new();
        for (i, group) in groups.iter_mut().enumerate() {
            let Some(Value::Array(all)) = group.get_mut("hooks") else { continue };
            let before = all.len();
            gone.extend(all.extract_if(.., |h| which(h)));
            if all.len() < before && all.is_empty() {
                empty.push(i);
            }
        }
        for i in empty.iter().rev() {
            if in_place {
                groups[*i] = nothing();
            } else {
                groups.remove(*i);
            }
        }
        // What was only there to keep a place has none to keep if nothing comes after it.
        while in_place && !empty.is_empty() && groups.last() == Some(&nothing()) {
            groups.pop();
        }
        groups.len() == before || !groups.is_empty()
    });
    if !gone.is_empty() && hooks.is_empty() {
        settings.shift_remove("hooks");
    }
    (settings, gone)
}

/// Reads a file with an object in JSON, and returns its text too. `None` if there is no such file.
fn read(file: &Path) -> Result<Option<(Object, String)>, String> {
    let wrong = |why: String| unreadable(file, &why);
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

fn unreadable(file: &Path, why: &str) -> String {
    format!("{} cannot be read, so nothing was changed: {}", file.display(), why.trim_end())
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

/// Puts a new text in a file, all of it or nothing, if it still says what it `was`. If the new one is
/// empty, the file goes. Returns whether it did.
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
        if same && text.is_empty() {
            fs::remove_file(&file)?;
        }
        if same && !text.is_empty() { fs::rename(&new, &file) } else { fs::remove_file(&new) }.map(|()| same)
    };
    write().inspect_err(|_| _ = fs::remove_file(&new))
}

fn home() -> Result<PathBuf, String> {
    let home = std::env::home_dir().filter(|h| h.is_absolute());
    home.ok_or_else(|| "it is not clear whose computer this is".into())
}

/// Where the command of an agent is. A program that was not started from a terminal does not have the
/// folders that a terminal looks in.
fn usual_program(agent: Agent) -> Option<PathBuf> {
    let name = agent.program();
    let names =
        if cfg!(windows) { vec![format!("{name}.exe"), format!("{name}.cmd")] } else { vec![name.into()] };
    let path = std::env::var_os("PATH").unwrap_or_default();
    let home = std::env::home_dir().unwrap_or_default();
    let usual =
        [".local/bin", ".claude/local", ".npm-global/bin", ".bun/bin", ".volta/bin"].map(|f| home.join(f));
    let shared = ["/opt/homebrew/bin", "/usr/local/bin"].map(PathBuf::from);
    // The app for the Mac brings its own.
    let app = (agent == Agent::Codex).then(|| PathBuf::from("/Applications/Codex.app/Contents/Resources"));
    let folders = std::env::split_paths(&path).chain(usual).chain(shared).chain(app);
    folders.flat_map(|f| names.iter().map(move |n| f.join(n))).find(|f| is_program(f))
}

fn is_program(file: &Path) -> bool {
    file.is_absolute() && file.is_file()
}

/// The same, but also asks the user's own shell, which takes a moment. It knows of any other place,
/// such as one for each version of Node.
fn program(agent: Agent) -> Option<PathBuf> {
    usual_program(agent).or_else(|| {
        let shell = std::env::var_os("SHELL").filter(|s| cfg!(unix) && !s.is_empty())?;
        let mut asked = Command::new(shell);
        // It may greet the user first.
        asked.args(["-ilc", &format!("echo wax:; command -v {}", agent.program())]);
        asked.stdin(Stdio::null()).stderr(Stdio::null());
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
        Some(PathBuf::from(lines.next()?)).filter(|f| is_program(f))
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

/// Whether `npx`, `pnpm dlx`, `bunx`, `uvx` or `pipx run` has put it in a folder that they clean up some day.
fn is_borrowed(program: &Path) -> bool {
    let folders: Vec<_> = program.iter().filter_map(|f| f.to_str()).collect();
    // These two have a number after them.
    let numbered =
        |f: &str, name| f.strip_prefix(name).is_some_and(|n| n.starts_with(|c: char| c.is_ascii_digit()));
    let alone = |f: &&str| matches!(*f, "_npx" | "archive-v0") || numbered(f, "dlx-") || numbered(f, "bunx-");
    let in_another = |f: &[&str]| match f {
        [pnpm, "dlx"] => pnpm.starts_with("pnpm"),
        [".cache" | "Caches", "pipx"] | ["pipx", ".cache" | "Cache"] => true,
        _ => false,
    };
    folders.iter().any(alone) || folders.windows(2).any(in_another)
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

/// A program and its arguments for both PowerShell, in which Codex runs a hook, and cmd, in which older versions of it do.
fn quoted_on_windows(words: &[String]) -> Vec<String> {
    let plain = |w: &str| w.chars().all(|c| c.is_alphanumeric() || r"\/._-:+~".contains(c));
    let quote = |w: &str| if plain(w) && !w.is_empty() { w.to_owned() } else { format!("\"{w}\"") };
    // PowerShell runs no program whose name begins with a quote, so only the folders that need it have some:
    // C:\Users\"Jane Doe"\wax.exe. In an argument, a program would take \" for a quote that belongs to it.
    let program = |w: &str| match w.split_once('\\') {
        Some((first, _)) if plain(first) => {
            let parts = w.split('\\').map(|f| if f.is_empty() { String::new() } else { quote(f) });
            parts.collect::<Vec<_>>().join("\\")
        }
        _ => quote(w),
    };
    words.iter().enumerate().map(|(i, w)| if i == 0 { program(w) } else { quote(w) }).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn object(v: Value) -> Object {
        let Value::Object(o) = v else { panic!() };
        o
    }
    fn at(folder: &Path, wax: &[&str]) -> Setup {
        Setup {
            agent: Agent::ClaudeCode,
            hooks: folder.join("settings.json"),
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
            assert_eq!(c.without_hooks(new.clone()).1.iter().map(since).collect::<Vec<_>>(), [7; 4]);
            // Another copy of Wax takes the place of the first.
            let moved = at(Path::new("/x"), &["/opt/wax", "--store", "/tmp/a store"]);
            let moved = moved.with_hooks(new.clone(), 9).unwrap();
            let text = Value::Object(moved.clone()).to_string();
            assert!(c.without_hooks(moved.clone()).1.len() == 4 && !text.contains("My Wax.app"), "{text}");
            if cfg!(not(windows)) {
                let hook = "\"/opt/wax --store '/tmp/a store' hook claude-code --since 9 || true\"";
                assert_eq!(text.matches(hook).count(), 4, "{text}");
            }
            for with in [new, moved] {
                let without = c.without_hooks(with).0;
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
        let (rest, gone) = c.without_wax_1(object(both));
        assert_eq!(
            rest,
            object(json!({"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "say done"}]}]}}))
        );
        assert_eq!(gone.len(), 1);
        // Unless something else is in the same command.
        const HOOK: &str = " hook claude-code --since ";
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
            assert_eq!(c.without_hooks(c.without_wax_1(own.clone()).0), (own.clone(), vec![]), "{command}");
            assert_eq!(c.shared(&own, mark).as_deref(), Some(command));
            assert!(c.alone(&own, true).unwrap_err().contains(command));
        }
        let nothing = c.with_hooks(object(json!({"hooks": null})), 7).unwrap();
        assert_eq!(nothing, c.with_hooks(object(json!({"hooks": {"Stop": null}})), 7).unwrap());
        assert!(c.with_hooks(object(json!({"hooks": []})), 7).is_err());
        assert!(c.with_hooks(object(json!({"hooks": {"Stop": {}}})), 7).is_err());
    }

    #[test]
    fn hooks_of_codex_keep_their_places() {
        let c = Setup { agent: Agent::Codex, ..at(Path::new("/x"), &["/opt/wax"]) };
        let hook = |command: &str| json!({"hooks": [{"type": "command", "command": command}]});
        let places = |all: &Object| {
            let groups = all["hooks"]["Stop"].as_array().unwrap().iter();
            groups.map(|g| g["hooks"][0]["command"].as_str().unwrap_or("").to_owned()).collect::<Vec<_>>()
        };
        let own = "/opt/wax hook codex --since 7 || true";
        let mut with = c.with_hooks(object(json!({"hooks": {"Stop": [hook("a")]}})), 7).unwrap();
        with["hooks"]["Stop"].as_array_mut().unwrap().push(hook("b"));
        if cfg!(not(windows)) {
            assert_eq!(places(&with), ["a", own, "b"]);
        }
        // Another copy of Wax goes where the first was, and nothing moves if it is taken away.
        let moved = Setup { agent: Agent::Codex, ..at(Path::new("/x"), &["/new/wax"]) };
        let moved = moved.with_hooks(with.clone(), 7).unwrap();
        assert_eq!((&*places(&moved)[0], &*places(&moved)[2]), ("a", "b"));
        let mut without = c.without_hooks(moved).0;
        assert_eq!(places(&without), ["a", "", "b"]);
        assert_eq!(without["hooks"].as_object().unwrap().len(), 1);
        assert_eq!(c.with_hooks(without.clone(), 7).unwrap(), with);
        // Until there is nothing after it.
        without["hooks"]["Stop"].as_array_mut().unwrap().pop();
        let with = c.with_hooks(without, 7).unwrap();
        assert_eq!(places(&c.without_hooks(with).0), ["a"]);
    }

    /// As Codex 0.180 wrote them down.
    #[test]
    fn what_codex_knows_a_hook_by() {
        let command = "/home/user/wax/v2/target/release/wax hook codex --since 1798452633633 || true";
        let stop = json!({"type": "command", "command": command, "timeout": 120, "async": true});
        let known = "sha256:89099b354c23e73dbb1cd08b58c48e699e6818dee31ddc313d74c90fb000615b";
        assert_eq!(hash("stop", &json!({"hooks": [stop]}), &stop), known);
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
    fn words_for_windows() {
        let is = |w: &[&str], quoted: &str| {
            let w: Vec<_> = w.iter().map(|w| w.to_string()).collect();
            assert_eq!(quoted_on_windows(&w).join(" "), quoted);
        };
        is(
            &[r"C:\Users\jane\wax.exe", "--store", r"D:\a\b.wax"],
            r"C:\Users\jane\wax.exe --store D:\a\b.wax",
        );
        is(&[r"C:\Program Files (x86)\wax.exe", "a b", ""], r#"C:\"Program Files (x86)"\wax.exe "a b" """#);
        is(&[r"\\server\my files\wax.exe"], r#"\\server\"my files"\wax.exe"#);
        is(&["wax", r"C:\Jane Doe\a.wax"], r#"wax "C:\Jane Doe\a.wax""#);
    }

    #[cfg(windows)]
    #[test]
    fn both_shells_of_windows_run_it() {
        // A folder such as this one, and a program that is on every computer and says what it is asked.
        let dir = tempfile::tempdir().unwrap();
        let folder = dir.path().join("Jane Doe's (new) & old, a=b;c");
        fs::create_dir(&folder).unwrap();
        let program = folder.join("find it.exe");
        fs::copy(Path::new(&std::env::var("SystemRoot").unwrap()).join("System32/findstr.exe"), &program)
            .unwrap();
        let file = folder.join("some text.txt");
        fs::write(&file, "the boat is red\r\nthe key is blue\r\n").unwrap();
        let words = [word(&program).unwrap(), "/c:key".into(), word(&file).unwrap()];
        let command = quoted_on_windows(&words).join(" ");
        assert_eq!(super::words(&json!({"command": command})).unwrap(), words);
        let mut cmd = Command::new("cmd.exe");
        std::os::windows::process::CommandExt::raw_arg(cmd.arg("/C"), &command);
        let mut powershell = Command::new("powershell.exe");
        powershell.args(["-NoProfile", "-Command", &command]);
        for mut shell in [cmd, powershell] {
            let out = shell.output().unwrap();
            let said = String::from_utf8_lossy(&out.stdout).trim().to_owned();
            assert_eq!(said, "the key is blue", "{command}: {}", String::from_utf8_lossy(&out.stderr));
        }
    }

    #[test]
    fn copies_to_run_once_are_told_from_others() {
        for kept in [
            "/usr/lib/node_modules/waxmcp-linux-x64/bin/wax",
            "/home/dlx-team/.local/share/uv/tools/wax/bin/wax",
            "/home/pipx/.local/pipx/venvs/wax/bin/wax",
        ] {
            assert!(!is_borrowed(Path::new(kept)), "{kept}");
        }
        let fetched = "node_modules/waxmcp-linux-x64/bin/wax";
        for folder in ["/home/a/.npm/_npx/0b52", "/home/a/.cache/pnpm/dlx/d5", "/tmp/bunx-0-waxmcp@latest"] {
            assert!(is_borrowed(&Path::new(folder).join(fetched)), "{folder}");
        }
        for folder in
            ["/home/a/.cache/uv/archive-v0/Xq3", "/home/a/.cache/pipx/5e1", "/home/a/.local/pipx/.cache/5e1"]
        {
            assert!(is_borrowed(&Path::new(folder).join("bin/wax")), "{folder}");
        }
    }

    #[test]
    fn settings_that_are_not_understood_stay() {
        let dir = tempfile::tempdir().unwrap();
        let c = at(dir.path(), &["/opt/wax"]);
        fs::write(&c.hooks, "{ // mine\n}").unwrap();
        assert!(c.change_hooks(|s| c.with_hooks(s, 7)).unwrap_err().contains("nothing was changed"));
        assert_eq!(fs::read_to_string(&c.hooks).unwrap(), "{ // mine\n}");
        for odd in ["{\"a\": 12345678901234567890123}", "{\"a\": 1, \"a\": 2}"] {
            fs::write(&c.hooks, odd).unwrap();
            assert!(c.change_hooks(|s| c.with_hooks(s, 7)).unwrap_err().contains("nothing was changed"));
            assert_eq!(fs::read_to_string(&c.hooks).unwrap(), odd);
        }
        fs::write(&c.hooks, "{\"b\": 1, \"a\": 2.50}").unwrap();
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
        c.change_hooks(|s| Ok(c.without_hooks(s).0)).unwrap();
        assert_eq!(c.state().unwrap().hooks, Hooks::None);
        assert_eq!(fs::read_to_string(&c.hooks).unwrap(), "{\n  \"b\": 1,\n  \"a\": 2.5\n}\n");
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
