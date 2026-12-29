//! `wax team`: memories that several people share.

use crate::{Outcome, Time, Together, agrees, count, is_agent, line, name, read_all, speaker, sync, tell};
use std::{
    io::{self, BufRead, IsTerminal, Write},
    sync::Arc,
    time::Duration,
};
use wax::{Entry, New, Page, Team, Through, Wax};

pub fn run(wax: &Wax, what: Option<Together>, out: &mut impl Write) -> Outcome {
    // What others get to see, and who they are, is for the user to say.
    let harmless =
        matches!(what, None | Some(Together::Members { .. } | Together::Sync { .. } | Together::List { .. }));
    if is_agent() && !harmless {
        return Err("an agent runs this command, and only the user can decide about this".to_owned().into());
    }
    match what {
        None => {
            let all = wax.teams()?;
            for t in &all {
                let store = match wax.team(t.number) {
                    Ok(store) => store,
                    Err(e) => {
                        writeln!(out, "{}: its memories cannot be used: {e}", called(t))?;
                        continue;
                    }
                };
                let n = count(store.stats()?.current as usize, "memory", "memories");
                writeln!(out, "{}: {n}, shared through {}", called(t), place_of(&store)?)?;
                writeln!(out, "  The others see what you save there as said by {}.", line(&t.me, 40))?;
            }
            if all.is_empty() {
                tell("You are in no team yet. `wax team new` begins one, and `wax team join` joins one.\n");
            }
        }
        Some(Together::New { name, place, me }) => {
            let me = me.or_else(sync::this_user).ok_or(NO_NAME.to_owned())?;
            let t = wax.begin_team(&name, &me, &sync::given(place))?;
            let store = wax.team(t.number)?;
            writeln!(
                out,
                "The team {} is there. The others will see you as {}.\n",
                called(&t),
                line(&t.me, 40)
            )?;
            writeln!(out, "Whoever is to join needs this invitation:\n\n  {}\n", store.invitation()?)?;
            writeln!(out, "Give it only to them, as whoever has it can read all that is in the team.")?;
            if store.sharing()?.is_some_and(|s| s.server.is_none()) {
                writeln!(out, "Also share the folder {} with them. They run:", place_of(&store)?)?;
                writeln!(out, "  wax team join FOLDER")?;
            } else {
                writeln!(out, "They run:\n  wax team join")?;
            }
            let name = sync::quoted(&line(&t.name, 40));
            writeln!(out, "\nNothing of yours is in it. `wax team share {name} m12` puts something there.")?;
        }
        Some(Together::Join { folder, me, anyway }) => {
            if io::stdin().is_terminal() {
                tell("The invitation, which begins with wax-team-: ");
            }
            let mut invitation = String::new();
            io::stdin().lock().read_line(&mut invitation)?;
            let me = me.or_else(sync::this_user).ok_or(NO_NAME.to_owned())?;
            let t = wax.join_team(&invitation, &me, folder.as_deref(), anyway).map_err(|e| match e {
                wax::Error::Moves(_) => format!("{e}. If it is right, add --anyway"),
                e => e.to_string(),
            })?;
            writeln!(out, "You are in the team {}. The others see you as {}.", called(&t), line(&t.me, 40))?;
            let store = wax.team(t.number)?;
            sync::now(&store, out)?;
            if store.devices()?.iter().any(|d| !d.here && d.name == t.me) {
                writeln!(
                    out,
                    "Somebody else in it is called {} too, unless that is another device of yours. Then Wax cannot tell \
                     what they say from what you say: `wax team leave`, and join again with another name after --me.",
                    line(&t.me, 40)
                )?;
            }
            read_all(&store)?;
        }
        Some(Together::Invitation { team }) => writeln!(out, "{}", find(wax, &team)?.1.invitation()?)?,
        Some(Together::Share { team, memories, space, yes }) => {
            let (t, store) = find(wax, &team)?;
            let all: Vec<Entry> = memories.iter().map(|m| name::current(wax, m)).collect::<Result<_, _>>()?;
            if let Some(e) = all.iter().find(|e| e.team.is_some()) {
                return Err(format!("{} is not yours but a team's", name::Name(e.seq)).into());
            }
            if !yes {
                let moments = wax.moments(&all.iter().map(|e| e.at).collect::<Vec<_>>())?;
                for (e, at) in all.iter().zip(moments) {
                    let (name, text) = (name::Name(e.seq), e.text.as_deref().unwrap_or(""));
                    let of = space.as_deref().unwrap_or(if e.space == wax::NOWHERE { "" } else { &e.space });
                    let of = if of.is_empty() { String::new() } else { format!(", for {}", line(of, 60)) };
                    // All of it, because all of it will be seen.
                    tell(&format!("{name}, from {}{of}: {}\n", Time(at), line(text, crate::ALL)));
                    if wax::has_secrets(text) {
                        tell(&format!("There seems to be a password or a key in {name}.\n"));
                    }
                }
                let who = others(&store)?;
                tell(&format!("Everybody in {} will see this{who}. Share it? [y/N] ", called(&t)));
                if !agrees()? {
                    return Err("nothing was shared".to_owned().into());
                }
            }
            let ids: Vec<_> = all.iter().map(|e| e.id).collect();
            let saved = wax.share_with(t.number, &ids, space.as_deref())?;
            for id in &saved.ids {
                writeln!(out, "{}", name::of(wax, *id)?)?;
            }
            send(&store, out)?;
        }
        Some(Together::Tell { team, text, space, rule, who }) => {
            let (_, store) = find(wax, &team)?;
            let id = store.remember(New { text, space, rule, who: speaker(who)?, ..New::default() })?;
            writeln!(out, "{}", name::of(wax, id)?)?;
            send(&store, out)?;
        }
        Some(Together::List { team, limit }) => {
            let (_, store) = find(wax, &team)?;
            let all = store.list(Page { most: limit, ..Page::default() })?;
            crate::list(wax, &all, out)?;
        }
        Some(Together::Members { team }) => {
            let (_, store) = find(wax, &team)?;
            let now = store.sync(Duration::from_secs(20), true);
            // Without its folder nobody knows them.
            let all = store.devices()?;
            if let Err(e) = now {
                writeln!(out, "{e}. This is how it was the last time:")?;
            }
            sync::list(&store, &all, out)?;
        }
        Some(Together::Sync { team }) => {
            let all = match team {
                Some(team) => vec![find(wax, &team)?],
                None => all(wax)?,
            };
            if all.is_empty() {
                tell("You are in no team.\n");
            }
            for (t, store) in all {
                writeln!(out, "{}", called(&t))?;
                sync::now(&store, out)?;
            }
        }
        Some(Together::Renew { team, place, yes }) => {
            let (t, store) = find(wax, &team)?;
            let through = match (place, store.sharing()?) {
                (Some(place), _) => sync::given(place),
                (None, Some(s)) if s.server.is_some() => Through::Server(s.server.unwrap_or_default()),
                _ => {
                    return Err("say in which folder it should go on, which has to be empty"
                        .to_owned()
                        .into());
                }
            };
            if !yes {
                tell(&format!(
                    "Everybody in {} has to join again with a new invitation{}. Go on? [y/N] ",
                    called(&t),
                    others(&store)?
                ));
                if !agrees()? {
                    return Err("nothing was changed".to_owned().into());
                }
            }
            store.renew(&through)?;
            writeln!(out, "This is the new invitation. Give it to all who are to stay in the team:\n")?;
            writeln!(out, "  {}\n", store.invitation()?)?;
            writeln!(
                out,
                "They join with it once more, with --anyway. Tell them yourself that it is from you."
            )?;
            writeln!(
                out,
                "Whoever does not get it keeps what is in the team now, and can still see what each of the others"
            )?;
            writeln!(out, "saves until that one has joined again. After that, nothing new.")?;
        }
        Some(Together::Leave { team, yes, anyway }) => {
            let t = known(wax, &team)?;
            if !yes {
                let n = wax.team(t.number).and_then(|s| s.stats()).map(|s| s.current as usize);
                let n = n.map_or("What there is".into(), |n| count(n, "memory", "memories"));
                tell(&format!(
                    "{n} of {} will be erased here. The others keep them. Leave? [y/N] ",
                    called(&t)
                ));
                if !agrees()? {
                    return Err("you are still in it".to_owned().into());
                }
            }
            let told = wax.leave_team(t.number, anyway).map_err(|e| match e {
                wax::Error::Unsent(_) => format!(
                    "you are still in {}, because {e}. Try again later, or leave it as it is with --anyway",
                    called(&t)
                ),
                e if !anyway => {
                    format!(
                        "you are still in {}, because {e}. With --anyway you leave it all the same",
                        called(&t)
                    )
                }
                e => e.to_string(),
            })?;
            writeln!(out, "You are not in {} any more.", called(&t))?;
            if !told {
                writeln!(
                    out,
                    "The server could not be reached, so the others may still see you in the list."
                )?;
            }
        }
    }
    Ok(())
}

const NO_NAME: &str = "say what the others should call you, with --me";

fn called(t: &Team) -> String {
    line(&t.name, 40)
}

fn all(wax: &Wax) -> Result<Vec<(Team, Arc<Wax>)>, wax::Error> {
    wax.teams()?.into_iter().map(|t| Ok((t.clone(), wax.team(t.number)?))).collect()
}

/// The team that the user means, and its store.
pub fn find(wax: &Wax, said: &str) -> Result<(Team, Arc<Wax>), String> {
    let team = known(wax, said)?;
    let store = wax.team(team.number).map_err(|e| e.to_string())?;
    Ok((team, store))
}

/// The team that the user means, by its name or its number.
fn known(wax: &Wax, said: &str) -> Result<Team, String> {
    let all = wax.teams().map_err(|e| e.to_string())?;
    let said = said.trim();
    let is_it = |t: &&Team| t.name.to_lowercase() == said.to_lowercase() || t.number.to_string() == said;
    let same: Vec<&Team> = all.iter().filter(is_it).collect();
    let names: Vec<String> = all.iter().map(called).collect();
    match (&same[..], &names[..]) {
        ([one], _) => Ok((*one).clone()),
        ([], []) => Err("you are in no team".into()),
        ([], _) => Err(format!("you are in no team called {}, but in {}", line(said, 40), names.join(", "))),
        // Whoever leads somebody to another team with its name should not get what is meant for this one.
        (some, _) => {
            let some: Vec<_> = some.iter().map(|t| format!("{} ({})", t.number, called(t))).collect();
            Err(format!("this could be more than one team; say its number: {}", some.join(" or ")))
        }
    }
}

/// The other members, as far as they are known.
fn others(team: &Wax) -> Result<String, wax::Error> {
    let mut all: Vec<String> =
        team.devices()?.iter().filter(|d| !d.here).map(|d| line(&d.name, 40)).collect();
    all.sort();
    all.dedup();
    Ok(if all.is_empty() { String::new() } else { format!(" ({})", all.join(", ")) })
}

fn place_of(team: &Wax) -> Result<String, wax::Error> {
    Ok(team.sharing()?.map_or("nothing".into(), |s| sync::through(&s)))
}

/// Has the others get what is new, if that is possible now.
fn send(team: &Wax, out: &mut impl Write) -> Outcome {
    out.flush()?;
    team.settle(Duration::from_secs(1))?;
    if let Err(e) = team.sync(Duration::from_secs(20), true) {
        tell(&format!("The others do not have it yet: {e}. Wax tries again later.\n"));
    }
    Ok(())
}
