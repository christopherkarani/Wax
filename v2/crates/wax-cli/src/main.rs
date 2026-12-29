//! The `wax` command.

mod call;
mod connect;
mod hook;
mod mcp;
mod name;
mod notes;
mod sync;
mod team;

use clap::{Args, Parser, Subcommand, ValueEnum};
use connect::{Agent, Hooks, Setup, State, Tools};
use std::{
    fmt,
    io::{self, BufRead, BufWriter, IsTerminal, Read, Write},
    path::PathBuf,
    process::ExitCode,
    sync::Arc,
    time::Duration,
};
use wax::{Ask, Entry, Imported, Moment, New, Page, Reader, Room, Shelves, Wax, Who, wax_1_stores};

/// Memory for AI agents, kept on this computer.
#[derive(Parser)]
#[command(name = "wax", version, max_term_width = 100)]
struct Command {
    /// The folder of the store [default: the one that the Wax app uses]
    #[arg(long, global = true, env = "WAX_STORE", value_name = "FOLDER", hide_env_values = true)]
    store: Option<PathBuf>,
    #[command(subcommand)]
    what: What,
}

#[derive(Subcommand)]
enum What {
    /// Save a memory
    Remember {
        /// What to save. Without it, the text comes from standard input
        text: Option<String>,
        /// What it belongs to, such as a project
        #[arg(long, default_value = "", hide_default_value = true)]
        space: String,
        /// Who said it [default: user, or agent if one runs this]
        #[arg(long, value_enum)]
        who: Option<Speaker>,
    },
    /// Print what was said about a question, ready for an AI to read
    Recall {
        /// A full question or sentence finds more than single words. Without one, you get how the
        /// latest conversations ended
        #[arg(default_value = "", hide_default_value = true)]
        question: String,
        #[command(flatten)]
        filter: Filter,
        /// About how many tokens to print at most
        #[arg(long, default_value_t = 2000)]
        tokens: usize,
        /// A little of everything instead of only what fits best, such as for how a project went or in what order
        /// things were done. Words like "summary" or "in what order" do the same, unless you say --wide=false
        #[arg(long, value_name = "true|false", num_args = 0..=1, require_equals = true, default_missing_value = "true")]
        wide: Option<bool>,
        /// Leave out what your teams remember
        #[arg(long)]
        mine: bool,
    },
    /// List what you want agents to do from now on, such as "always run the tests first"
    ///
    /// Wax finds such rules in what you say, if you say it in English, and tells them to every
    /// agent that works on the same project.
    #[command(args_conflicts_with_subcommands = true)]
    Rules {
        #[command(subcommand)]
        change: Option<Change>,
        /// Only those for this project. May be given several times
        #[arg(long)]
        space: Vec<String>,
    },
    /// List memories, the newest first
    List {
        /// Only what belongs to this
        #[arg(long)]
        space: Option<String>,
        /// How many
        #[arg(short = 'n', long, default_value_t = 20)]
        limit: usize,
        /// Only those before this memory
        #[arg(long, value_name = "MEMORY")]
        before: Option<String>,
    },
    /// Print a memory in full, and what it said before
    Show {
        /// Its name, such as m12
        memory: String,
    },
    /// Replace the text of a memory
    Correct {
        /// Its name, such as m12
        memory: String,
        /// All that it should say from now on
        text: String,
        /// Who says so
        #[arg(long, value_enum)]
        who: Option<Speaker>,
    },
    /// Erase memories for good
    Forget {
        /// Their names, such as m12
        #[arg(required = true)]
        memories: Vec<String>,
        /// Do not ask first
        #[arg(long)]
        yes: bool,
    },
    /// List the spaces, the largest first
    Spaces,
    /// Say how much is in the store
    Stats,
    /// Check every file of the store, and make damaged index files again
    Check,
    /// Bring in what is already on this computer. Doing it again adds only what is new
    Import {
        #[command(subcommand)]
        from: Origin,
    },
    /// Have Claude Code or Codex save every conversation, and tell its agent what was said before
    ///
    /// This adds hooks to its settings, and tools for its agent. It takes effect in conversations
    /// that begin after it. Without a name, it says what is set up.
    Connect {
        agent: Option<Agent>,
        /// Also if something else goes by the name of wax there, such as Wax 1
        #[arg(long)]
        replace: bool,
        /// Say it in JSON, for programs
        #[arg(long, hide = true)]
        json: bool,
    },
    /// Take away what connect has set up. The memories stay
    Disconnect { agent: Agent },
    /// Keep the memories on several devices the same, through a folder or a Wax server
    ///
    /// The folder is one that a service such as iCloud Drive, Dropbox or Syncthing brings to all of them. Everything
    /// in it or on the server is encrypted. Once it is set up, this happens by itself while the Wax app is open or a
    /// connected agent works. Without a subcommand, it happens now.
    Sync {
        #[command(subcommand)]
        what: Option<Share>,
    },
    /// Remember things together with other people
    ///
    /// A team has a memory of its own, which reaches its members through a shared folder or a Wax server. Nothing of
    /// yours gets into it unless you put it there. What the team remembers is found along with your own memories, with
    /// the name of whoever saved it. Without a subcommand, you get the teams that you are in.
    Team {
        #[command(subcommand)]
        what: Option<Together>,
    },
    /// Have a language model write notes about long conversations, for questions about a whole project
    ///
    /// A few lines say what was done, in what order, what was decided and why. Without them, a question about months of
    /// work finds only some of what was said. Claude Code writes them, with your account, or another command that you
    /// choose. This is off until you turn it on, because whoever writes them gets to read what was said. Without a
    /// subcommand, it says how things stand.
    Notes {
        #[command(subcommand)]
        what: Option<Notes>,
        /// Say it in JSON, for programs
        #[arg(long, hide = true)]
        json: bool,
    },
    /// What an agent runs by itself once it is connected
    #[command(hide = true)]
    Hook {
        agent: Agent,
        /// When it was connected, in milliseconds since 1970. Nothing older is saved
        #[arg(long)]
        since: i64,
    },
    /// Give an AI agent tools to use the store, over the Model Context Protocol
    Mcp {
        /// The project the agent works on [default: the one of the folder it starts in]
        #[arg(long)]
        project: Option<String>,
    },
    /// Do what a request in JSON says, for programs
    ///
    /// Without a request, each line of standard input is one, and gets one line back. Those with an
    /// "call" get it back with the reply, and are worked on at the same time.
    Call {
        /// Such as {"do": "stats"}
        request: Option<String>,
    },
}

#[derive(Subcommand)]
enum Change {
    /// Save a new rule
    Add {
        text: String,
        /// The project that it is for [default: every project]
        #[arg(long, default_value = "", hide_default_value = true)]
        space: String,
    },
    /// List what agents say that you want from now on. It is no rule until you say so with `on`
    Suggestions {
        /// Only those for this project. May be given several times
        #[arg(long)]
        space: Vec<String>,
    },
    /// Make a rule of something you said, or of a suggestion
    On {
        /// Its name, such as m12
        memory: String,
    },
    /// Say that something is no rule, and should not be suggested either. The memory stays
    Off {
        /// Its name, such as m12
        memory: String,
    },
}

#[derive(Subcommand)]
enum Share {
    /// Share this store, and get the code that other devices need to join
    Start {
        /// A folder of its own, which need not be there yet, or the address of a Wax server, such as
        /// https://wax.example.com [default: Wax in your iCloud Drive]
        #[arg(value_name = "FOLDER OR SERVER")]
        place: Option<PathBuf>,
        /// What to call this device [default: the name of the computer]
        #[arg(long)]
        name: Option<String>,
    },
    /// Join a store that another device shares. It asks for the code. Both keep all they have
    Join {
        /// The same folder, here, or the same server [default: Wax in your iCloud Drive]
        #[arg(value_name = "FOLDER OR SERVER")]
        place: Option<PathBuf>,
        /// What to call this device [default: the name of the computer]
        #[arg(long)]
        name: Option<String>,
    },
    /// List the devices, and what each still has to get or to forget
    Status,
    /// Print the code again
    Code,
    /// Take a device off the list, such as one that is lost. It keeps its memories and the code
    Remove {
        /// Its name
        device: String,
    },
    /// Stop sharing on this device. The memories stay here and on the other devices
    Stop,
}

#[derive(Subcommand)]
enum Together {
    /// Begin a team, and get the invitation that others need to join
    New {
        /// What to call it
        name: String,
        /// A folder of its own, which you then share with the others, such as in iCloud Drive or Dropbox, or the
        /// address of a Wax server
        #[arg(value_name = "FOLDER OR SERVER")]
        place: PathBuf,
        /// What the others should call you [default: your name on this computer]
        #[arg(long)]
        me: Option<String>,
    },
    /// Join a team. It asks for the invitation
    Join {
        /// The folder that somebody in the team shared with you. Not if the team uses a server
        folder: Option<PathBuf>,
        /// What the others should call you [default: your name on this computer]
        #[arg(long)]
        me: Option<String>,
        /// Go with a team that you are in already to another place
        #[arg(long)]
        anyway: bool,
    },
    /// Print the invitation again
    Invitation { team: String },
    /// Give a team a copy of memories of yours. What it has of them already is brought up to date
    Share {
        team: String,
        /// Their names, such as m12
        #[arg(required = true)]
        memories: Vec<String>,
        /// The project that it is for [default: the one that the memory belongs to]
        #[arg(long)]
        space: Option<String>,
        /// Do not ask first
        #[arg(long)]
        yes: bool,
    },
    /// Save something that only the team remembers
    Tell {
        team: String,
        text: String,
        /// The project that it is for [default: every project]
        #[arg(long, default_value = "", hide_default_value = true)]
        space: String,
        /// Suggest it to the others as a rule. Each of them decides
        #[arg(long)]
        rule: bool,
        /// Who says it
        #[arg(long, value_enum)]
        who: Option<Speaker>,
    },
    /// List what a team remembers, the newest first
    List {
        team: String,
        /// How many
        #[arg(short = 'n', long, default_value_t = 20)]
        limit: usize,
    },
    /// List who is in a team, and what each still has to get or to forget
    Members { team: String },
    /// Exchange what is new now. Otherwise this happens by itself while the Wax app is open or an agent works
    Sync { team: Option<String> },
    /// Go on with a new invitation, so that somebody who does not get it hears nothing new from the team
    Renew {
        team: String,
        /// Where to go on: an empty folder, or a Wax server [default: the same server]
        #[arg(value_name = "FOLDER OR SERVER")]
        place: Option<PathBuf>,
        /// Do not ask first
        #[arg(long)]
        yes: bool,
    },
    /// Leave a team. What it remembers is erased here, and the others keep it
    Leave {
        team: String,
        /// Even if something that you saved or forgot in it has not reached the others
        #[arg(long)]
        anyway: bool,
        /// Do not ask first
        #[arg(long)]
        yes: bool,
    },
}

#[derive(Subcommand)]
enum Notes {
    /// Have them written by themselves from now on, after your conversations with a connected agent
    On {
        /// Instead of Claude Code: reads a request from standard input and prints the answer. This stays until `off`
        #[arg(long, value_name = "COMMAND")]
        with: Option<String>,
        /// How many requests there may be in 24 hours [default: 20]
        #[arg(long, value_name = "NUMBER")]
        a_day: Option<u32>,
    },
    /// Do not have them written by themselves any more
    Off,
    /// Have those written now that are missing, the latest first
    Write {
        /// Instead of Claude Code or what you chose with `on`
        #[arg(long, value_name = "COMMAND")]
        with: Option<String>,
        /// How many [default: 10]
        #[arg(long, value_name = "NUMBER")]
        most: Option<usize>,
        /// Only if it is on, and as often as is allowed
        #[arg(long, hide = true, conflicts_with_all = ["with", "most"])]
        by_itself: bool,
    },
}

#[derive(Subcommand)]
enum Origin {
    /// The conversations that Claude Code keeps
    ClaudeCode {
        /// Where they are [default: ~/.claude/projects]
        folder: Option<PathBuf>,
    },
    /// The conversations that Codex keeps, except for those that a program had with it
    Codex {
        /// Where they are [default: ~/.codex]
        folder: Option<PathBuf>,
    },
    /// What Wax 1 remembers, except for what was forgotten or replaced. Its stores are not changed
    #[command(name = "wax-1")]
    Wax1 {
        /// Its files [default: ~/.wax/memory.wax]
        stores: Vec<PathBuf>,
    },
}

#[derive(Args)]
struct Filter {
    /// Only what belongs to this. May be given several times
    #[arg(long)]
    space: Vec<String>,
    /// Only what was said on this day or later
    #[arg(long, value_name = "YYYY-MM-DD")]
    since: Option<String>,
    /// Only what was said on this day or earlier
    #[arg(long, value_name = "YYYY-MM-DD")]
    until: Option<String>,
}

#[derive(Clone, Copy, ValueEnum)]
enum Speaker {
    User,
    Agent,
    Tool,
    Document,
}
impl From<Speaker> for Who {
    fn from(s: Speaker) -> Self {
        match s {
            Speaker::User => Who::User,
            Speaker::Agent => Who::Agent,
            Speaker::Tool => Who::Tool,
            Speaker::Document => Who::Document,
        }
    }
}

/// What stops a command.
enum Failure {
    /// Something to tell the user.
    Said(String),
    /// Nobody reads the output any more, as with `wax list | head`.
    Unread,
}
type Outcome<T = ()> = Result<T, Failure>;

impl From<wax::Error> for Failure {
    fn from(e: wax::Error) -> Self {
        Self::Said(e.to_string())
    }
}
impl From<io::Error> for Failure {
    fn from(e: io::Error) -> Self {
        match e.kind() {
            io::ErrorKind::BrokenPipe => Self::Unread,
            _ => Self::Said(e.to_string()),
        }
    }
}
impl From<String> for Failure {
    fn from(why: String) -> Self {
        Self::Said(why)
    }
}

fn main() -> ExitCode {
    let command = Command::try_parse().unwrap_or_else(|e| {
        // An agent takes 2 for an objection of a hook. If this version does not know what one of
        // another version wants, that is no reason to stop the user.
        if std::env::args().any(|a| a == "hook") && e.use_stderr() {
            tell(&e.to_string());
            std::process::exit(1);
        }
        e.exit()
    });
    // Not locked, because an agent gets its answers from several threads.
    let mut out = BufWriter::new(io::stdout());
    match run(command, &mut out).and_then(|()| Ok(out.flush()?)) {
        Ok(()) | Err(Failure::Unread) => ExitCode::SUCCESS,
        Err(Failure::Said(why)) => {
            // What was done before it went wrong comes first.
            let _ = out.flush();
            tell(&format!("wax: {why}\n"));
            ExitCode::FAILURE
        }
    }
}

/// Says something that is not part of the output.
fn tell(text: &str) {
    // Nobody may be reading it.
    let _ = io::stderr().write_all(text.as_bytes());
}

/// Where the store is if nobody says otherwise. The app for the Mac uses the same one.
fn usual_store() -> Option<PathBuf> {
    let set = |name: &str| std::env::var_os(name).map(PathBuf::from).filter(|p| p.is_absolute());
    let home = std::env::home_dir().filter(|h| h.is_absolute());
    if cfg!(target_vendor = "apple") {
        Some(home?.join("Library/Application Support/Wax/memory.wax"))
    } else if cfg!(windows) {
        Some(set("LOCALAPPDATA").or_else(|| Some(home?.join("AppData/Local")))?.join("Wax/memory.wax"))
    } else {
        Some(set("XDG_DATA_HOME").or_else(|| Some(home?.join(".local/share")))?.join("wax/memory.wax"))
    }
}

/// An agent on this computer, and the store that it should use.
fn setup(agent: Agent, store: &Option<PathBuf>) -> Result<Setup, String> {
    // Codex does not hand this on to the tools of its agent, which would then look elsewhere.
    let set = !cfg!(target_vendor = "apple") && std::env::var_os("XDG_DATA_HOME").is_some();
    let usual = if agent == Agent::Codex && set { usual_store() } else { None };
    Setup::new(agent, store.clone().or(usual).as_deref())
}

/// What is set up, for programs.
fn in_json(state: &State) -> serde_json::Value {
    serde_json::json!({
        "there": state.there,
        "tools": state.tools == Tools::Ours,
        "saves": state.hooks == Hooks::Ours && !state.off,
        "off": state.off,
        "asks": state.asks,
        "elsewhere": state.tools == Tools::Old || state.hooks == Hooks::Old,
        "any": matches!(state.tools, Tools::Ours | Tools::Old) || state.hooks != Hooks::None,
        "other": state.other(),
        "wax_1": state.other().is_some_and(|o| state.wax_1.is_some() || o.contains("waxmcp")),
    })
}

/// What is set up, for people.
fn in_words(agent: Agent, state: &State) -> String {
    let name = agent.name();
    if !state.there {
        return format!("{name} is not on this computer.\n");
    }
    let hooks = match state.hooks {
        Hooks::Ours if state.off => "is set up to save conversations, but its settings turn all hooks off",
        Hooks::Ours => "saves every conversation in this store, and begins each with what was said before",
        Hooks::Old => "saves conversations, but with another copy of Wax or in another store",
        Hooks::None => "does not save conversations",
    };
    let tools = match &state.tools {
        Tools::Ours => "has the tools of Wax".to_owned(),
        Tools::Old => "has the tools of another copy of Wax or for another store".to_owned(),
        Tools::Other(o) => format!("has other tools called wax: {o}"),
        Tools::None => "does not have the tools of Wax".to_owned(),
    };
    let mut all = format!("{name} {hooks}.\nIts agent {tools}.\n");
    if state.asks && !state.off {
        all += &format!(
            "But first it asks whether it may run the hooks of Wax. Start {name}, and choose to trust them.\n"
        );
    }
    if state.complains {
        all += &format!(
            "You also have hooks in config.toml. {name} complains about that at each start, but runs all of them.\n"
        );
    }
    if let Some(old) = &state.wax_1 {
        all += &format!("It also still uses Wax 1: {old}\n");
    }
    all
}

fn run(mut command: Command, out: &mut (impl Write + Send)) -> Outcome {
    let none = "it is not clear where your files are; say where the store is with --store";
    let store = command.store.filter(|s| !s.as_os_str().is_empty());
    let folder = store.clone().or_else(usual_store).ok_or(none.to_owned())?;
    if let What::Mcp { project } = command.what {
        return Ok(mcp::serve(folder, project)?);
    }
    match &command.what {
        What::Hook { agent, since } => return Ok(hook::run(*agent, &folder, *since, out)?),
        What::Connect { agent, replace, json } => {
            if let Some(agent) = agent {
                setup(*agent, &store)?.connect(*replace)?;
            }
            // One with settings that cannot be read says nothing about the other.
            let agents = agent.map_or(Agent::ALL.to_vec(), |a| vec![a]);
            let all = agents.into_iter().map(|a| (a, setup(a, &store).and_then(|s| s.state())));
            if *json {
                let state = |(a, state): (Agent, Result<State, String>)| {
                    let state = state.as_ref().map(in_json);
                    (a.id().to_owned(), state.unwrap_or_else(|why| serde_json::json!({ "error": why })))
                };
                let all: serde_json::Map<_, _> = all.map(state).collect();
                return Ok(writeln!(out, "{}", serde_json::Value::Object(all))?);
            }
            for (i, (agent, state)) in all.enumerate() {
                let gap = if i > 0 { "\n" } else { "" };
                match state {
                    Ok(state) => write!(out, "{gap}{}", in_words(agent, &state))?,
                    Err(why) => writeln!(out, "{gap}{}: {why}", agent.name())?,
                }
            }
            return Ok(());
        }
        What::Disconnect { agent } => {
            let setup = setup(*agent, &store)?;
            setup.disconnect()?;
            return Ok(write!(out, "{}", in_words(*agent, &setup.state()?))?);
        }
        _ => {}
    }
    match &mut command.what {
        // It could have made up what the user says in there.
        What::Import { .. } if is_agent() => {
            return Err("an agent runs this command, and only the user can bring in conversations, in a terminal where no agent runs commands or in the Wax app".to_owned().into());
        }
        What::Import { from: Origin::ClaudeCode { folder } } => find(Agent::ClaudeCode, folder)?,
        What::Import { from: Origin::Codex { folder } } => find(Agent::Codex, folder)?,
        What::Import { from: Origin::Wax1 { stores } } if stores.is_empty() => {
            *stores = wax_1_stores();
            if stores.is_empty() {
                return Err("there is no store of Wax 1 in ~/.wax/memory.wax; say where it is"
                    .to_owned()
                    .into());
            }
        }
        _ => {}
    }
    // Only what saves something makes a store. Otherwise a mistake in its name would go unseen.
    let saves = matches!(
        command.what,
        What::Remember { .. }
            | What::Import { .. }
            | What::Call { .. }
            | What::Rules { change: Some(Change::Add { .. }), .. }
            | What::Sync { what: Some(Share::Start { .. } | Share::Join { .. }) }
            | What::Team { what: Some(Together::New { .. } | Together::Join { .. }) }
    );
    if !saves && !folder.exists() {
        return Err(format!("there is no store in {} yet", folder.display()).into());
    }
    let wax = Wax::open(&folder, Reader::bundled()).inspect_err(|e| {
        // A program reads the output.
        if let What::Call { .. } = command.what {
            let _ = writeln!(out, "{}", wax::json::failure(e));
        }
    })?;
    match command.what {
        What::Remember { text, space, who } => {
            let text = match text {
                Some(t) => t,
                None => {
                    let mut t = String::new();
                    io::stdin().lock().read_to_string(&mut t)?;
                    t.trim().to_owned()
                }
            };
            let id = wax.remember(New { text, space, who: speaker(who)?, ..New::default() })?;
            // One memory is read in no time, and is then ready for the first question.
            wax.settle(Duration::from_secs(1))?;
            writeln!(out, "{}", name::of(&wax, id)?)?;
        }
        What::Recall { question, filter, tokens, wide, mine } => {
            let since = filter.since.map(|d| wax.day(&d)).transpose()?.map(|d| d.start);
            let until = filter.until.map(|d| wax.day(&d)).transpose()?.map(|d| d.end);
            let shelves = Shelves { spaces: filter.space, ..Shelves::default() };
            let ask = Ask { shelves, since, until, only_own: mine, wide, ..Ask::new(question) };
            let b = wax.brief(&ask, Room { tokens, lasting: true, ahead: None })?;
            if b.text.is_empty() {
                tell("Nothing was found.\n");
            }
            write!(out, "{}", b.text)?;
        }
        What::Rules { change: None, space } => {
            let shelves = Shelves { spaces: space, ..Shelves::default() };
            let all = wax.rules(&shelves)?;
            let moments = wax.moments(&all.iter().map(|r| r.entry.at).collect::<Vec<_>>())?;
            for (r, m) in all.iter().zip(moments) {
                let text = r.entry.text.as_deref().unwrap_or("");
                let parts: Vec<&str> = r.parts.iter().filter_map(|p| text.get(p.clone())).collect();
                let (name, text) = (name::Name(r.entry.seq), line(&parts.join(" … "), 200));
                writeln!(out, "{name:<8} {}  {}: {text}", Time(m), space_of(&r.entry))?;
            }
            if all.is_empty() {
                tell("There are no rules yet.\n");
            }
            match wax.suggestions(&shelves)?.len() {
                0 => {}
                1 => tell("One is suggested to you. See it with `wax rules suggestions`.\n"),
                n => tell(&format!("{n} are suggested to you. See them with `wax rules suggestions`.\n")),
            }
        }
        What::Rules { change: Some(Change::Suggestions { space }), .. } => {
            let all = wax.suggestions(&Shelves { spaces: space, ..Shelves::default() })?;
            let moments = wax.moments(&all.iter().map(|e| e.at).collect::<Vec<_>>())?;
            for (e, m) in all.iter().zip(moments) {
                // All of it, because the user has to know what becomes a rule.
                let (name, text) = (name::Name(e.seq), line(e.text.as_deref().unwrap_or(""), ALL));
                writeln!(out, "{name:<8} {}  {:<8} {}: {text}", Time(m), who(e), space_of(e))?;
            }
            if all.is_empty() {
                tell("There are no suggestions.\n");
            }
        }
        What::Rules { change: Some(_), .. } if is_agent() => {
            let why = "only the user can say what is a rule, in a terminal where no agent runs commands or on the Rules page of the Wax app";
            return Err(why.to_owned().into());
        }
        What::Rules { change: Some(Change::Add { text, space }), .. } => {
            let id = wax.remember(New { text, space, rule: true, ..New::default() })?;
            wax.settle(Duration::from_secs(1))?;
            writeln!(out, "{}", name::of(&wax, id)?)?;
        }
        What::Rules { change: Some(Change::On { memory }), .. } => {
            let old = name::current(&wax, &memory)?;
            // If an agent said it, the user now says it too, which is a new memory.
            let (id, is_of_team) = (wax.set_rule(old.id, true)?, old.team.is_some());
            wax.settle(Duration::from_secs(1))?;
            let new = wax.get(id)?.unwrap_or(old);
            let (name, text) = (name::Name(new.seq), line(new.text.as_deref().unwrap_or(""), ALL));
            // The team may have another name for the project.
            let of = if is_of_team { format!(" {}", space_of(&new)) } else { String::new() };
            writeln!(out, "{name}{of}: {text}")?;
        }
        What::Rules { change: Some(Change::Off { memory }), .. } => {
            wax.set_rule(name::current(&wax, &memory)?.id, false)?;
        }
        What::List { space, limit, before } => {
            let before = before.map(|b| name::find(&wax, &b)).transpose()?.map(|e| e.seq);
            let page = Page { space: space.as_deref(), before, most: limit, ended: false };
            list(&wax, &wax.list(page)?, out)?;
        }
        What::Show { memory } => {
            let e = name::find(&wax, &memory)?;
            let all = wax.history(e.id)?;
            let moments = wax.moments(&all.iter().map(|e| e.at).collect::<Vec<_>>())?;
            for (i, (e, m)) in all.iter().zip(moments).enumerate() {
                let state = match (&e.text, e.current) {
                    (None, _) => ", forgotten",
                    (_, false) => ", replaced since",
                    _ => "",
                };
                let gap = if i > 0 { "\n" } else { "" };
                writeln!(out, "{gap}{} {}  {}, {}{state}", name::Name(e.seq), Time(m), who(e), space_of(e))?;
                let text = e.text.as_deref().unwrap_or("");
                // A text may have been made to do something to a terminal.
                match io::stdout().is_terminal() {
                    true => writeln!(out, "{}", text.replace(|c| wax::unseen(c) && c != '\n', ""))?,
                    false => writeln!(out, "{text}")?,
                }
            }
        }
        What::Correct { memory, text, who } => {
            let old = name::current(&wax, &memory)?;
            for_the_user(&old)?;
            let id = wax.correct(old.id, &text, speaker(who)?)?;
            wax.settle(Duration::from_secs(1))?;
            writeln!(out, "{}", name::of(&wax, id)?)?;
            for copy in wax.shared_with(id)? {
                let (team, new) = (copy.team.as_deref().unwrap_or(""), name::of(&wax, id)?);
                let (team, again) = (line(team, 40), sync::quoted(&line(team, 40)));
                tell(&format!(
                    "The team {team} still has what it said before. `wax team share {again} {new}` changes that.\n"
                ));
            }
        }
        What::Forget { memories, yes } => {
            let all: Vec<Entry> =
                memories.iter().map(|m| name::current(&wax, m)).collect::<Result<_, _>>()?;
            all.iter().try_for_each(for_the_user)?;
            for e in &all {
                if is_agent() && wax.is_changed_by_others(e.id)? {
                    let name = name::Name(e.seq);
                    return Err(format!("somebody in a team has changed their copy of {name}, which would be erased too, so only the user can do this, in a terminal where no agent runs commands or in the Wax app").into());
                }
            }
            // Where it is erased for others too.
            let mut teams = Vec::new();
            for e in &all {
                let copies = if e.team.is_some() { vec![e.clone()] } else { wax.shared_with(e.id)? };
                for c in copies {
                    let Some(team) = wax.team_of(&c)? else { continue };
                    if !teams.iter().any(|(_, t)| Arc::ptr_eq(t, &team)) {
                        teams.push((line(c.team.as_deref().unwrap_or(""), 40), team));
                    }
                }
            }
            if !yes {
                for e in &all {
                    tell(&format!("{}: {}\n", name::Name(e.seq), line(e.text.as_deref().unwrap_or(""), 200)));
                }
                for (name, _) in &teams {
                    tell(&format!("The whole team {name} will not have it any more either.\n"));
                }
                tell("Erase this for good, and everything it said before? [y/N] ");
                if !agrees()? {
                    return Err("nothing was erased".to_owned().into());
                }
            }
            let f = wax.forget(&all.iter().map(|e| e.id).collect::<Vec<_>>())?;
            let notes = match f.notes {
                0 => String::new(),
                n => format!(" and {} that Wax had made of what was said there", count(n, "note", "notes")),
            };
            writeln!(out, "Erased {}{notes}.", count(f.ids.len(), "memory", "memories"))?;
            if !f.complete {
                let why = wax.trouble();
                let why = why.unwrap_or("another program still uses an old index file".into());
                writeln!(out, "Not every copy is gone yet: {why}. Wax erases the rest later.")?;
            }
            out.flush()?;
            sync::after_forgetting(&wax, out)?;
            for (_, team) in &teams {
                sync::after_forgetting(team, out)?;
            }
        }
        What::Sync { what } => sync::run(&wax, what, out)?,
        What::Team { what } => team::run(&wax, what, out)?,
        What::Notes { what, json } => notes::run(&wax, &folder, what, json, out)?,
        What::Spaces => {
            for (space, n) in wax.spaces()? {
                let space = if space.is_empty() { "(none)".to_owned() } else { line(&space, 100) };
                writeln!(out, "{n:>8}  {space}")?;
            }
        }
        What::Stats => {
            let s = wax.stats()?;
            let size = |bytes: u64| format!("{:.1} MB", bytes as f64 / 1e6);
            writeln!(out, "{}", folder.display())?;
            writeln!(
                out,
                "{} in {}",
                count(s.current as usize, "memory", "memories"),
                count(s.spaces as usize, "space", "spaces")
            )?;
            writeln!(out, "{} not read yet", s.unread)?;
            writeln!(out, "{} of log, {} of index", size(s.log_bytes), size(s.index_bytes))?;
        }
        What::Check => match wax.check()? {
            0 => writeln!(out, "Everything is as it should be.")?,
            n => writeln!(
                out,
                "{} damaged. Making them again.",
                count(n, "index file was", "index files were")
            )?,
        },
        What::Import { from: Origin::ClaudeCode { folder } } => {
            brought(&wax, wax.import_claude_code(&folder.unwrap_or_default())?, out)?;
        }
        What::Import { from: Origin::Codex { folder } } => {
            brought(&wax, wax.import_codex(&folder.unwrap_or_default())?, out)?;
        }
        What::Import { from: Origin::Wax1 { stores } } => {
            let m = wax.import_wax_1(&stores)?;
            if m.stores > 0 {
                let (memories, stores) =
                    (count(m.memories, "memory", "memories"), count(m.stores, "store", "stores"));
                writeln!(out, "{memories} in {stores} of Wax 1, {} of them new.", m.new)?;
            }
            if m.withdrawn > 0 {
                writeln!(out, "Forgot {} here that Wax 1 does not remember any more.", m.withdrawn)?;
            }
            for (n, why) in [
                (m.forgotten, "that were forgotten"),
                (m.over, "that were replaced or are over"),
                (m.unreadable, "that are damaged"),
                (m.too_long, "that are too long"),
                (m.private, "with nothing but passwords or private parts in them"),
            ] {
                if n > 0 {
                    writeln!(out, "Left out {n} {why}.")?;
                }
            }
            out.flush()?;
            read_all(&wax)?;
            if !m.failed.is_empty() {
                let why = m.failed.iter().map(|(store, why)| format!("{}: {why}", store.display()));
                return Err(why.collect::<Vec<_>>().join("\n").into());
            }
        }
        What::Call { request: Some(r) } => writeln!(out, "{}", call::answer(&wax, &r))?,
        What::Call { request: None } => call::serve(&wax, io::stdin().lock(), out)?,
        What::Mcp { .. } | What::Hook { .. } | What::Connect { .. } | What::Disconnect { .. } => {
            unreachable!()
        }
    }
    Ok(())
}

/// Fills in where an agent keeps its conversations, and makes sure that there is something.
fn find(agent: Agent, folder: &mut Option<PathBuf>) -> Outcome {
    let from = folder.take().map_or_else(|| agent.conversations(), Ok)?;
    std::fs::read_dir(&from).map_err(|e| format!("{}: {e}", from.display()))?;
    *folder = Some(from);
    Ok(())
}

/// Says what came in from an agent, and waits for the model to read it.
fn brought(wax: &Wax, i: Imported, out: &mut impl Write) -> Outcome {
    let messages = count(i.messages, "message", "messages");
    let conversations = count(i.conversations, "conversation", "conversations");
    writeln!(out, "{messages} in {conversations}, {} of them new.", i.new)?;
    if i.too_long > 0 {
        writeln!(out, "Left out {} that are too long.", i.too_long)?;
    }
    if i.unread > 0 {
        let files = count(i.unread, "file", "files");
        writeln!(out, "Wax does not know how to read {files}, perhaps because they are too old.")?;
    }
    out.flush()?;
    read_all(wax)
}

/// Waits for the model to read everything, and says how far it is.
fn read_all(wax: &Wax) -> Outcome {
    let mut said = false;
    while !wax.settle(Duration::from_secs(1))? {
        let unread = wax.stats()?.unread;
        if io::stderr().is_terminal() && unread > 0 {
            tell(&format!(
                "\rReading them, {unread} to go. You can stop this; Wax goes on when you next use it. "
            ));
            said = true;
        }
    }
    if said {
        tell("\nDone.\n");
    }
    Ok(())
}

fn count(n: usize, one: &str, several: &str) -> String {
    format!("{n} {}", if n == 1 { one } else { several })
}

fn who(e: &Entry) -> String {
    let who = match e.who {
        Who::User => "user",
        Who::Agent => "agent",
        Who::Tool => "tool",
        Who::Document => "document",
        Who::Note => "notes",
        Who::Member => "",
    };
    let by = e.by.as_deref().map(|b| line(b, 40)).filter(|b| !b.is_empty());
    match (who, by) {
        // Or somebody who is called so would seem to be the user.
        ("", by) => format!("by {}", by.unwrap_or_else(|| "somebody".into())),
        (who, None) => who.into(),
        (who, Some(by)) => format!("{who} of {by}"),
    }
}

fn space_of(e: &Entry) -> String {
    let space = line(&e.space, 60);
    match e.team.as_deref().map(|t| line(t, 40)) {
        None if space.is_empty() => "-".into(),
        None => space,
        Some(team) if space.is_empty() => format!("({team})"),
        Some(team) => format!("{space} ({team})"),
    }
}

/// One line for each.
fn list(wax: &Wax, all: &[Entry], out: &mut impl Write) -> Outcome {
    let moments = wax.moments(&all.iter().map(|e| e.at).collect::<Vec<_>>())?;
    for (e, m) in all.iter().zip(moments) {
        let text = line(e.text.as_deref().unwrap_or(""), 100);
        writeln!(out, "{:<8} {}  {:<8} {}: {text}", name::Name(e.seq), Time(m), who(e), space_of(e))?;
    }
    Ok(())
}

/// Whether the user says yes.
fn agrees() -> io::Result<bool> {
    let mut answer = String::new();
    io::stdin().lock().read_line(&mut answer)?;
    Ok(matches!(answer.trim(), "y" | "Y" | "yes" | "Yes"))
}

/// What others in a team rely on is not for an agent to change.
fn for_the_user(e: &Entry) -> Result<(), String> {
    match &e.team {
        Some(team) if is_agent() => Err(format!(
            "{} belongs to the team {}, so only the user can change it, in a terminal where no agent runs commands or in the Wax app",
            name::Name(e.seq),
            line(team, 40)
        )),
        _ => Ok(()),
    }
}

/// Whether an agent runs this command, as far as that can be known. Whoever wants to can hide it.
fn is_agent() -> bool {
    // Claude Code sets the first one for the commands that it runs, and Codex the others.
    let set = |name: &str| std::env::var_os(name).is_some_and(|v| !v.is_empty());
    ["CLAUDECODE", "CODEX_THREAD_ID", "CODEX_CI"].into_iter().any(set)
}

/// Who says what is saved. What the user says can be a rule, so an agent must not pass for the user.
fn speaker(who: Option<Speaker>) -> Result<Who, String> {
    match who {
        Some(Speaker::User) if is_agent() => {
            Err("an agent runs this command, so it cannot be the user who says this".into())
        }
        None if is_agent() => Ok(Who::Agent),
        who => Ok(who.unwrap_or(Speaker::User).into()),
    }
}

/// For a line with a whole text.
const ALL: usize = usize::MAX;

/// The beginning of a text, on one line and without anything that a person would not see.
fn line(text: &str, most: usize) -> String {
    // Much more than is shown, but not a whole book.
    let start = text.chars().take(most.saturating_mul(4)).map(|c| if c.is_whitespace() { ' ' } else { c });
    let start: String = start.filter(|&c| !wax::unseen(c)).collect();
    let words: Vec<&str> = start.split_whitespace().collect();
    let mut out = words.join(" ");
    if let Some((end, _)) = out.char_indices().nth(most) {
        out.truncate(end);
        out.push('…');
    }
    out
}

struct Time(Option<Moment>);
impl fmt::Display for Time {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self.0 {
            Some(m) => write!(f, "{:04}-{:02}-{:02} {:02}:{:02}", m.year, m.month, m.day, m.hour, m.minute),
            None => write!(f, "{:16}", "date unknown"),
        }
    }
}
