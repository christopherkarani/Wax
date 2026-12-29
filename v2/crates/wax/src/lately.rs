//! What was said last, for when there is no question yet.

use crate::{
    Ask, Brief, Room, Wax, Who,
    brief::{LABEL, RULES_LATELY, Rules, Told},
    everywhere::in_team,
};
use std::{
    cmp::Reverse,
    collections::HashMap,
    ops::Range,
    time::{SystemTime, UNIX_EPOCH},
};
use wax_core::brief::tokens;
use wax_store::{Entry, Result};

/// The most conversations to look at, and the last messages of each.
const MOST: (usize, usize) = (12, 400);
/// The most of what others saved for each project of a team.
const NEWS: usize = 12;
/// Something shorter that the user said, such as "yes, go on", says nothing without the rest.
const SHORT: usize = 16;
/// The least of a long message that is worth having, in tokens.
const FEW: usize = 16;

impl Wax {
    /// What the user asked for from now on, and how the latest conversations ended, the way
    /// [`brief`](Self::brief) writes it. Each message is only there up to some length. What was
    /// saved outside of a conversation comes first, but gets no more than a third of the room. Of
    /// `ask`, only where and when to look counts.
    pub(crate) fn lately(&self, ask: &Ask, how: Room) -> Result<Brief> {
        let rules = self.rules_for(ask, how.tokens / RULES_LATELY, &HashMap::new())?;
        let brief = self.lately_with(&rules, ask, how)?;
        let left = how.tokens.saturating_sub(brief.tokens + LABEL);
        if rules.left == 0 || left < 4 * LABEL {
            return Ok(brief);
        }
        // The conversations did not need all of the room.
        let rules = self.rules_for(ask, rules.tokens + left, &HashMap::new())?;
        self.lately_with(&rules, ask, how)
    }

    fn lately_with(&self, rules: &Rules, ask: &Ask, how: Room) -> Result<Brief> {
        let (s, room) = (&self.shared, how.tokens);
        let time = ask.since.unwrap_or(i64::MIN)..ask.until.unwrap_or(i64::MAX);
        let all = s.store()?.latest(&ask.shelves, time.clone(), MOST)?;
        // One has nothing left if that was forgotten just now.
        let all: Vec<Vec<Entry>> =
            all.into_iter().filter(|c| !c.is_empty()).map(|c| s.all_dressed(c)).collect();
        let (notes, talks): (Vec<_>, Vec<_>) = all.iter().partition(|c| c[0].thread.is_empty());
        let (mut news, complete) = self.news_of_teams(ask, time)?;
        news.retain(|e| !rules.all.iter().any(|(r, _)| r.entry.text == e.text));
        // Whatever clock says so, nothing is from later than now.
        let now = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64);
        news.sort_by_key(|e| Reverse(e.saved.min(now)));
        let untold = |e: &&Entry| !rules.are(e.seq);

        let mut chosen: Vec<(&Entry, Range<usize>)> = Vec::new();
        // How much of a memory fits into `most` and what is left, if that is worth having.
        let fit = |e: &Entry, most: usize, left: &mut usize| -> Option<Range<usize>> {
            let text = e.text.as_deref().unwrap_or("");
            let most = most.min(left.saturating_sub(LABEL));
            let (end, long) = self.beginning(text, most);
            // The first few words of something long only take up space.
            let fits = end == text.len() || most >= FEW;
            fits.then(|| {
                *left -= long + LABEL;
                0..end
            })
        };
        let mut left = room.saturating_sub(rules.tokens + 4 * LABEL);
        let mut notes: Vec<&Entry> = notes.into_iter().flatten().filter(untold).collect();
        notes.sort_unstable_by_key(|e| Reverse((e.saved, e.seq)));
        // What others say does not take the place of what the user has.
        for (notes, part) in [(notes, 3), (news.iter().collect(), 6)] {
            let mut share = left / part;
            left -= share;
            for e in notes {
                let Some(part) = fit(e, room / 8, &mut share) else { break };
                chosen.push((e, part));
            }
            left += share;
        }
        for (i, talk) in talks.iter().enumerate() {
            let mut share = if i + 1 == talks.len() { left } else { left / 2 };
            left -= share;
            let long = |e: &&Entry| e.text.as_deref().is_some_and(|t| t.len() >= SHORT);
            let mut asked =
                talk.iter().filter(|e| matches!(e.who, Who::User | Who::Member)).filter(long).filter(untold);
            let answer = talk.iter().find(|e| e.who == Who::Agent);
            // The answer may be long, but should leave some of the room to what it was about.
            let first = asked.next().map(|e| (e, room / 8));
            let then = answer.map(|e| (e, (share / 2).min(room / 4)));
            for (e, most) in first.into_iter().chain(then).chain(asked.map(|e| (e, room / 8))) {
                let Some(part) = fit(e, most, &mut share) else { break };
                chosen.push((e, part));
            }
            left += share;
        }

        let mut brief = Brief { complete, ..Brief::default() };
        // Headings are not counted above, so perhaps the last ones do not fit.
        while !(chosen.is_empty() && rules.all.is_empty()) {
            let told = chosen.iter().map(|(entry, part)| Told {
                entry,
                score: 0.0,
                timely: false,
                parts: vec![part.clone()],
            });
            let next = self.written(rules, told.collect(), how)?;
            if next.tokens <= room {
                brief = Brief { complete, ..next };
                break;
            }
            if chosen.is_empty() {
                break;
            }
            chosen.pop();
        }
        Ok(brief)
    }

    /// What others in the user's teams saved last. False if one of these cannot be asked.
    fn news_of_teams(&self, ask: &Ask, time: Range<i64>) -> Result<(Vec<Entry>, bool)> {
        let mut news = Vec::new();
        if ask.only_own {
            return Ok((news, true));
        }
        let own = self.shared.store()?;
        let whole = self.shared.each_team(|t, team| {
            let store = t.shared.store()?;
            let Some(look) = in_team(&ask.shelves, &own, &store)? else { return Ok(()) };
            let all = store.latest(&look, time.clone(), (MOST.0, NEWS))?.into_iter().flatten();
            news.extend(all.map(|e| t.shared.dressed(e)).filter(|e| !team.is_me(e.by.as_deref())));
            Ok(())
        })?;
        Ok((news, whole))
    }

    /// Where to end a text so that it takes no more than so many tokens, between two words if there
    /// are any, and how many it takes then.
    pub(crate) fn beginning(&self, text: &str, most: usize) -> (usize, usize) {
        // Hardly any text has more letters to a token.
        let mut end = text.floor_char_boundary(most.saturating_mul(12));
        loop {
            let long = tokens(self.shared.reader.pieces(&text[..end]).len(), end);
            if long <= most || end == 0 {
                return (end, long);
            }
            let less = text.floor_char_boundary((end * most / long).min(end - 1));
            end = match text[..less].rfind(char::is_whitespace) {
                Some(space) if space * 2 > less => space,
                _ => less,
            };
        }
    }
}
