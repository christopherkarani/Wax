//! The time that a question names, such as "What did I do on 4 December?" or "yesterday". The texts of memories seldom
//! say when they were said, so the words alone find nothing.

use crate::subject::only_asks;

/// A day, counted from the first one of 1970.
pub(crate) type Day = i64;

/// Days that a question is about.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Days {
    pub first: Day,
    /// The first one that is too late.
    pub end: Day,
    /// The question does not say which year, so this is the latest one that is not in the future.
    pub any_year: bool,
    /// It only says that it was not long ago, as "recently" does.
    pub vague: bool,
}
impl Days {
    fn new(first: Day, end: Day) -> Self {
        Self { first, end, any_year: false, vague: false }
    }
    /// The same days so many years earlier. `None` for a 29 February that there was not.
    pub fn years_before(self, years: i64) -> Option<Self> {
        let back = |day: Day| {
            let (year, month, of_month) = date(day);
            self::day(year - years, month, of_month)
        };
        let long = self.end - self.first;
        let first = match back(self.first) {
            None if long == 1 => return None,
            first => first.or_else(|| back(self.first + 1))?,
        };
        let end = back(self.end).filter(|_| long > 1).unwrap_or(first + long);
        Some(Self { first, end, ..self })
    }
    /// The latest of these days, in any year, that do not begin after `day`.
    fn up_to(self, day: Day) -> Option<Self> {
        let years = date(self.first).0 - date(day).0;
        (years..years + 9).filter_map(|n| self.years_before(n)).find(|d| d.first <= day)
    }
}

const MONTHS: [&str; 12] = [
    "january",
    "february",
    "march",
    "april",
    "may",
    "june",
    "july",
    "august",
    "september",
    "october",
    "november",
    "december",
];
const WEEKDAYS: [&str; 7] = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"];
const ORDINAL: [&str; 4] = ["st", "nd", "rd", "th"];
const NUMBERS: [&str; 13] = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
];

/// The year, month and day of the month.
fn date(day: Day) -> (i64, u32, u32) {
    // Counts from the 1st of March of the year 0, so that a leap day is the last one of its year.
    let z = day + 719_468;
    let era = z.div_euclid(146_097);
    let of_era = z.rem_euclid(146_097);
    let year = (of_era - of_era / 1460 + of_era / 36_524 - of_era / 146_096) / 365;
    let of_year = of_era - (365 * year + year / 4 - year / 100);
    let m = (5 * of_year + 2) / 153;
    let month = if m < 10 { m + 3 } else { m - 9 };
    let year = year + era * 400 + (month <= 2) as i64;
    (year, month as u32, (of_year - (153 * m + 2) / 5 + 1) as u32)
}

/// `None` if there is no such day.
pub(crate) fn day(year: i64, month: u32, of_month: u32) -> Option<Day> {
    let y = year - (month <= 2) as i64;
    let era = y.div_euclid(400);
    let of_era = y.rem_euclid(400);
    let of_year = (153 * (month as i64 + if month > 2 { -3 } else { 9 }) + 2) / 5 + of_month as i64 - 1;
    let day = era * 146_097 + of_era * 365 + of_era / 4 - of_era / 100 + of_year - 719_468;
    (date(day) == (year, month, of_month)).then_some(day)
}

/// The first day of a month, which may be more than 12 or less than 1.
fn month(year: i64, month: i64) -> Day {
    let m = month - 1;
    day(year + m.div_euclid(12), m.rem_euclid(12) as u32 + 1, 1).expect("every month begins")
}

/// 0 for a Monday.
fn weekday(day: Day) -> i64 {
    (day + 3).rem_euclid(7)
}

/// The day as it is written in the log.
pub(crate) fn written(day: Day) -> String {
    let (year, month, of_month) = date(day);
    format!("{year:04}-{month:02}-{of_month:02}")
}

/// How a word goes on.
#[derive(Clone, Copy, PartialEq)]
enum Gap {
    /// Something else comes between it and the next, such as a space.
    Apart,
    /// With a hyphen or a slash, as in 2023-12-04 or 5-7.
    Joined,
    /// With something else and no space, as in 2023.1 or v3_12.
    Glued,
    /// With a bracket, as in "1) May I ask?".
    Closed,
}

struct Words<'a> {
    all: Vec<&'a str>,
    gaps: Vec<Gap>,
    /// Whether it is written with a capital letter.
    capital: Vec<bool>,
    /// Whether it stands behind an apostrophe, as in Dec '25.
    short: Vec<bool>,
}
impl<'a> Words<'a> {
    /// `lower` is `text` in small letters.
    fn new(text: &str, lower: &'a str) -> Self {
        let mut words = Self { all: Vec::new(), gaps: Vec::new(), capital: Vec::new(), short: Vec::new() };
        let mut start = 0;
        while let Some(n) = lower[start..].find(char::is_alphanumeric) {
            start += n;
            let rest = &lower[start..];
            let end = start + rest.find(|c: char| !c.is_alphanumeric()).unwrap_or(rest.len());
            words.all.push(&lower[start..end]);
            words.capital.push(text.as_bytes()[start].is_ascii_uppercase());
            words.short.push(lower[..start].ends_with(['\'', '’']));
            let mut next = lower[end..].chars();
            let (gap, after) = (next.next(), next.next());
            words.gaps.push(match gap {
                Some(')' | ']') => Gap::Closed,
                _ if !after.is_some_and(char::is_alphanumeric) => Gap::Apart,
                Some('-' | '/' | '–') => Gap::Joined,
                Some('.' | '_' | ':' | '@' | '#' | '=' | '+') => Gap::Glued,
                _ => Gap::Apart,
            });
            start = end;
        }
        words
    }
    fn gap(&self, i: usize) -> Gap {
        self.gaps.get(i).copied().unwrap_or(Gap::Apart)
    }
    fn is_short(&self, i: usize) -> bool {
        self.short.get(i) == Some(&true)
    }
    fn is_joined(&self, i: usize) -> bool {
        self.gap(i) == Gap::Joined
    }
    /// Whether the word is part of something else, such as a version or the name of a file.
    fn is_part(&self, i: usize) -> bool {
        self.gap(i) == Gap::Glued || i > 0 && self.gap(i - 1) == Gap::Glued
    }
    fn at(&self, i: usize) -> &'a str {
        self.all.get(i).copied().unwrap_or("")
    }
    /// The word so many before `i`.
    fn before(&self, i: usize, back: usize) -> &'a str {
        i.checked_sub(back).map_or("", |i| self.at(i))
    }

    fn month(&self, i: usize) -> Option<u32> {
        let w = self.at(i);
        let is =
            |m: &&str| w == *m || (w.len() == 3 && m.starts_with(w)) || (w == "sept" && *m == "september");
        MONTHS.iter().position(is).map(|n| n as u32 + 1)
    }
    fn weekday(&self, i: usize) -> Option<i64> {
        WEEKDAYS.iter().position(|d| *d == self.at(i)).map(|n| n as i64)
    }
    fn year(&self, i: usize) -> Option<i64> {
        let w = self.at(i);
        if w.len() == 2 && self.is_short(i) {
            return w.parse().ok().map(|n: i64| 2000 + n);
        }
        let year = (w.len() == 4 && !self.is_part(i)).then(|| w.parse().ok()).flatten()?;
        // In 2024 lines of code.
        const COUNTED: [&str; 10] =
            ["lines", "files", "rows", "tests", "tokens", "bytes", "items", "entries", "records", "words"];
        ((1970..2200).contains(&year) && !COUNTED.contains(&self.at(i + 1))).then_some(year)
    }
    /// The year of a month or a day, such as 2023, last year or "of last year", and how many words it takes.
    fn year_of(&self, i: usize, today: Day) -> (Option<i64>, usize) {
        let of = (self.at(i) == "of") as usize;
        let present = date(today).0;
        match (self.at(i + of), self.at(i + of + 1)) {
            ("last", "year") => (Some(present - 1), of + 2),
            ("this", "year") => (Some(present), of + 2),
            _ => match self.year(i + of) {
                Some(year) => (Some(year), of + 1),
                None => (None, 0),
            },
        }
    }
    /// 4, or 4th.
    fn of_month(&self, i: usize) -> Option<u32> {
        let w = self.at(i);
        let w = ORDINAL.iter().find_map(|end| w.strip_suffix(end)).unwrap_or(w);
        let n = (w.len() <= 2 && !self.is_part(i) && !self.is_short(i)).then(|| w.parse().ok()).flatten()?;
        (1..=31).contains(&n).then_some(n)
    }
    /// One day of a month or several, as in 5-7, 5 to 7, or 5 and 7: the first, the last, and how many words that takes.
    fn days(&self, i: usize) -> Option<(u32, u32, usize)> {
        let first = self.of_month(i)?;
        let and = !self.is_joined(i) as usize;
        let goes_on =
            and == 0 || matches!(self.at(i + 1), "and" | "or" | "to" | "till" | "until" | "through");
        let last = if goes_on { self.of_month(i + 1 + and).filter(|last| *last > first) } else { None };
        Some(last.map_or((first, first, 1), |last| (first, last, 2 + and)))
    }
    /// "May" and "march" are also other words. `days` is where the days of the month are, if there are any, and `end` is
    /// the word after all of it.
    fn is_month(&self, i: usize, days: Option<usize>, end: usize) -> bool {
        if !matches!(self.at(i), "may" | "march" | "mar") || self.capital[i] {
            return true;
        }
        let (before, after) = (self.before(days.map_or(i, |d| d.min(i)), 1), self.at(end));
        match days {
            // Which of the 3 may I delete?
            Some(d) if d < i => {
                let is_day = ORDINAL.iter().any(|e| self.at(d).ends_with(e)) || after.is_empty();
                is_day
                    || ["on", "since", "before", "after", "between", "from", "until", "till", "by"]
                        .contains(&before)
            }
            // Did it say it may 2 times?
            Some(_) => !["it", "that", "this", "which", "who", "i", "you", "he", "she", "we", "they"]
                .contains(&before),
            // This may fail.
            None if before == "this" => after.is_empty(),
            None => !["be", "not", "have", "also"].contains(&after),
        }
    }
    fn count(&self, i: usize) -> Option<i64> {
        let w = self.at(i);
        match w {
            "a" | "an" => Some(1),
            "couple" => Some(2),
            "few" => Some(3),
            _ => NUMBERS.iter().position(|n| *n == w).map(|n| n as i64).or_else(|| w.parse().ok()),
        }
        .filter(|n| (1..1000).contains(n))
    }
}

/// How long a unit is, in days.
fn unit(word: &str) -> Option<i64> {
    match word.strip_suffix('s').unwrap_or(word) {
        "day" | "night" => Some(1),
        "week" | "weekend" => Some(7),
        "month" => Some(30),
        "year" => Some(365),
        _ => None,
    }
}

/// A question with more times than this is likely to be a log or a list that somebody put into it.
const MOST: usize = 4;

/// Days that a question names.
struct Named {
    days: Days,
    /// A day or a month whose year the question tells.
    dated: bool,
    /// The words that say so.
    first: usize,
    end: usize,
}

/// Words that say nothing about what somebody wants to know, only that it is about what was done. Besides these there are
/// those that only ask.
#[rustfmt::skip]
const PLAIN: &[&str] = &[
    "an", "at", "build", "built", "change", "changed", "continue", "doing", "done", "finish", "finished", "fix",
    "fixed", "from", "get", "give", "go", "going", "happen", "happened", "in", "learn", "learned", "leave", "left",
    "let", "list", "made", "make", "my", "now", "off", "our", "recap", "show", "start", "started", "stop",
    "stopped", "summary", "up", "went", "work", "worked", "working",
];

/// Whether a question asks for nothing but what was at some time, such as "What did we do yesterday?".
pub fn only_names_a_time(question: &str) -> bool {
    let lower = question.to_ascii_lowercase();
    let mut any = false;
    let is_plain = sentences(question, &lower).into_iter().all(|sentence| {
        let w = Words::new(&question[sentence.clone()], &lower[sentence]);
        // Whatever day it is, the same words say so.
        let times = in_sentence(&w, 20_000);
        any |= !times.is_empty();
        let of_time = |i: usize| times.iter().any(|t| (t.first..t.end).contains(&i));
        (0..w.all.len()).all(|i| PLAIN.contains(&w.at(i)) || only_asks(w.at(i)) || of_time(i))
    });
    any && is_plain
}

/// All days that a question names, as somebody says it who asks on the day `today`. Only in English, except for days
/// such as 2026-12-28.
pub(crate) fn named(question: &str, today: Day) -> Vec<Days> {
    let lower = question.to_ascii_lowercase();
    let mut all: Vec<Days> = Vec::new();
    for sentence in sentences(question, &lower) {
        let w = Words::new(&question[sentence.clone()], &lower[sentence]);
        all.extend(in_sentence(&w, today).into_iter().map(|n| n.days));
        if all.len() > MOST {
            return Vec::new();
        }
    }
    let mut there = Vec::new();
    all.retain(|d| {
        !there.contains(d) && {
            there.push(*d);
            true
        }
    });
    all
}

/// The words of a question that name a time, as bytes.
pub(crate) fn times(question: &str) -> Vec<std::ops::Range<usize>> {
    let lower = question.to_ascii_lowercase();
    let mut all = Vec::new();
    for sentence in sentences(question, &lower) {
        let w = Words::new(&question[sentence.clone()], &lower[sentence]);
        // Whatever day it is, the same words say so.
        let place = |i: usize| w.all[i].as_ptr() as usize - lower.as_ptr() as usize;
        let named = in_sentence(&w, 20_000).into_iter().filter(|n| n.first < n.end);
        all.extend(named.map(|n| place(n.first)..place(n.end - 1) + w.all[n.end - 1].len()));
    }
    if all.len() > MOST { Vec::new() } else { all }
}

/// Where each sentence is, for "Fix this. May I ask why?" says nothing about a month.
fn sentences(text: &str, lower: &str) -> Vec<std::ops::Range<usize>> {
    let mut all = Vec::new();
    let mut start = 0;
    for (i, c) in lower.char_indices() {
        let next = i + c.len_utf8();
        let is_end = match c {
            // Not where a long line was only broken.
            '\n' => {
                let line = text[next..].split('\n').next().unwrap_or("");
                let goes_on = |c: char| {
                    c.is_lowercase()
                        || c.is_uppercase() && MONTHS.iter().any(|m| lower[next..].starts_with(&m[..3]))
                };
                !line.starts_with(goes_on)
            }
            '?' | '!' | ';' | ':' | '.' => {
                // Not after "Dec. 4".
                let word = lower[start..i].rsplit(|c: char| !c.is_alphanumeric()).next().unwrap_or("");
                let is_short = c == '.'
                    && (word == "sept" || MONTHS.iter().any(|m| word.len() == 3 && m.starts_with(word)));
                !is_short && lower[next..].chars().next().is_none_or(char::is_whitespace)
            }
            _ => false,
        };
        if is_end {
            all.push(start..next);
            start = next;
        }
    }
    all.push(start..lower.len());
    all
}

fn in_sentence(w: &Words, today: Day) -> Vec<Named> {
    let mut all: Vec<Named> = Vec::new();
    let mut i = 0;
    while i < w.all.len() {
        let calendar = on_calendar(w, i, today, all.last().map(|last| last.end));
        let dated = calendar.is_some_and(|(d, _)| !d.any_year && d.end - d.first < 365);
        match calendar.or_else(|| from_today(w, i, today)) {
            Some((days, words)) => {
                let (days, first) = around(w, i, days, today);
                all.push(Named { days, dated, first, end: i + words });
                i += words;
            }
            None => i += 1,
        }
    }
    // In "between March and May 2023" the year is that of both.
    for n in (1..all.len()).rev() {
        let (a, b) = (&all[n - 1], &all[n]);
        let is_list = a.end == b.first
            || a.end + 1 == b.first && matches!(w.at(a.end), "and" | "or")
            || is_range(w, a, b);
        if b.dated && a.days.any_year && is_list {
            let (day, dated) = (b.days.first, Days { any_year: false, ..a.days });
            if let Some(days) = dated.up_to(day) {
                (all[n - 1].days, all[n - 1].dated) = (days, true);
            }
        }
    }
    let mut some: Vec<Named> = Vec::new();
    for mut one in all {
        if let Some(before) = some.last_mut().filter(|b| is_range(w, b, &one)) {
            // From November to January.
            let first = match before.days.any_year && one.days.any_year {
                true => before.days.up_to(one.days.first).map_or(before.days.first, |d| d.first),
                false => before.days.first,
            };
            if first < one.days.end {
                one.days.first = first;
                one.days.any_year &= before.days.any_year;
                (before.days, before.end) = (one.days, one.end);
                continue;
            }
        }
        // Whatever was so by then may have been said long before.
        if !matches!(w.before(one.first, 1), "by" | "until" | "till") {
            some.push(one);
        }
    }
    some
}

/// Whether it is from one to another.
fn is_range(w: &Words, a: &Named, b: &Named) -> bool {
    let to = matches!(
        (w.before(a.first, 1), w.at(a.end)),
        ("between", "and") | ("from", "to" | "till" | "until" | "through")
    );
    (a.end + 1 == b.first && to) || (a.end == b.first && w.is_joined(a.end - 1))
}

/// A date at the word `i`, and how many words it takes. `after` is where the one before it ended, if there is one.
fn on_calendar(w: &Words, i: usize, today: Day, after: Option<usize>) -> Option<(Days, usize)> {
    // Without a year it is the last time that there was such a day.
    let of_days = |year: Option<i64>, month: u32, first: u32, last: u32| -> Option<Days> {
        let of = |year: i64| Some(Days::new(day(year, month, first)?, day(year, month, last)? + 1));
        match year {
            Some(year) => of(year),
            None => (0..9)
                .filter_map(|back| of(date(today).0 - back))
                .find(|d| d.first <= today)
                .map(|d| Days { any_year: true, ..d }),
        }
    };
    // 2023-12-04, also in the name of a file, and before the time of day.
    if w.is_joined(i) && w.at(i).len() == 4 && w.at(i + 1).len() == 2 {
        let year = w.at(i).parse().ok().filter(|y| (1970..2200).contains(y))?;
        let part = |s: &str, most: u32| s.parse().ok().filter(|n: &u32| (1..=most).contains(n));
        let month = part(w.at(i + 1), 12)?;
        if w.is_joined(i + 1) {
            let last = w.at(i + 2).split('t').next().filter(|s| s.len() == 2)?;
            let day = day(year, month, part(last, 31)?)?;
            return Some((Days::new(day, day + 1), 3));
        }
        // Not a number such as ABC-2023-12.
        let is_part = w.gap(i + 1) != Gap::Apart || i > 0 && w.gap(i - 1) != Gap::Apart;
        return (!is_part).then(|| (whole(year, month), 2));
    }
    if let Some(year) = w.year(i) {
        let is_named = match w.before(i, 1) {
            "in" | "during" | "of" | "since" | "year" | "early" | "mid" | "late" | "between" | "from"
            | "before" | "after" => true,
            // In 2024 and 2025.
            "and" | "or" | "to" | "till" | "until" | "through" => after.is_some_and(|end| end + 1 == i),
            _ => after == Some(i),
        };
        return is_named.then(|| (Days::new(month(year, 1), month(year + 1, 1)), 1));
    }
    if let Some((first, last, words)) = w.days(i) {
        // 4 December, 4th of December, 5 to 7 December.
        let of = (w.at(i + words) == "of") as usize;
        let at = i + words + of;
        let m = w.month(at).filter(|_| w.gap(i + words - 1) != Gap::Closed)?;
        let (year, long) = w.year_of(at + 1, today);
        let end = at + 1 + long;
        let is_month = of > 0 || year.is_some() || w.is_month(at, Some(i), end);
        return is_month.then(|| of_days(year, m, first, last)).flatten().map(|d| (d, end - i));
    }
    let m = w.month(i).filter(|_| !w.is_part(i))?;
    let the = (w.at(i + 1) == "the") as usize;
    if let Some((first, last, words)) = w.days(i + 1 + the) {
        let at = i + 1 + the + words;
        let (year, long) = w.year_of(at, today);
        let end = at + long;
        let is_month = year.is_some() || w.is_month(i, Some(i + 1 + the), end);
        return is_month.then(|| of_days(year, m, first, last)).flatten().map(|d| (d, end - i));
    }
    if let (Some(year), long) = w.year_of(i + 1, today) {
        return Some((whole(year, m), 1 + long));
    }
    // Alone it may be a name, or not a month at all, as in "it may".
    let before = w.before(i, 1);
    let is_time = match before {
        "in" | "of" | "during" | "since" | "until" | "till" | "by" | "before" | "after" | "last" | "this"
        | "early" | "late" | "mid" | "between" | "around" => true,
        // What is from June may be from somebody of that name.
        "from" => !matches!(m, 4..=6 | 8) || matches!(w.at(i + 1), "to" | "till" | "until" | "through"),
        "and" | "or" | "to" | "through" => after.is_some(),
        // In March, April and May.
        _ => after == Some(i),
    };
    if !is_time || !w.is_month(i, None, i + 1) {
        return None;
    }
    let days = Days { any_year: true, ..whole(date(today).0, m) };
    // Not even the present month is the last one.
    let (year, present, _) = date(today);
    let latest = if before == "last" { month(year, present as i64) - 1 } else { today };
    Some((days.up_to(latest)?, 1))
}

fn whole(year: i64, m: u32) -> Days {
    Days::new(month(year, m as i64), month(year, m as i64 + 1))
}

/// A time that is said from today, such as "yesterday", at the word `i`, and how many words it takes.
fn from_today(w: &Words, i: usize, today: Day) -> Option<(Days, usize)> {
    let is_one = ["today", "tonight", "yesterday", "recently", "lately"].contains(&w.at(i));
    if w.is_part(i) || is_one && (w.is_joined(i) || i > 0 && w.is_joined(i - 1)) {
        // Of a name, as in date.today() or /recently-played.
        return None;
    }
    let monday = today - weekday(today);
    let (year, this_month, _) = date(today);
    let next = w.at(i + 1);
    let some = |first: Day, end: Day, words: usize| Some((Days::new(first, end), words));
    match w.at(i) {
        "today" | "tonight" => some(today, today + 1, 1),
        "yesterday" => some(today - 1, today, 1),
        "recently" | "lately" => Some((Days { vague: true, ..Days::new(today - 30, today + 1) }, 1)),
        "other" if next == "day" && w.before(i, 1) == "the" => {
            Some((Days { vague: true, ..Days::new(today - 14, today + 1) }, 2))
        }
        // Tuesday last week, and last week on Tuesday.
        "this" | "last" if next == "week" && w.weekday(i + 2 + (w.at(i + 2) == "on") as usize).is_some() => {
            let on = (w.at(i + 2) == "on") as usize;
            let day = monday - if w.at(i) == "last" { 7 } else { 0 } + w.weekday(i + 2 + on)?;
            some(day, day + 1, 3 + on)
        }
        _ if w.weekday(i).is_some() && {
            let of = (next == "of") as usize;
            matches!(w.at(i + 1 + of), "this" | "last") && w.at(i + 2 + of) == "week"
        } =>
        {
            let of = (next == "of") as usize;
            let day = monday - if w.at(i + 1 + of) == "last" { 7 } else { 0 } + w.weekday(i)?;
            some(day, day + 1, 3 + of)
        }
        "this" => match next {
            "morning" | "afternoon" | "evening" => some(today, today + 1, 2),
            "week" | "weekend" => some(monday, today + 1, 2),
            "month" => some(month(year, this_month as i64), today + 1, 2),
            "year" => some(month(year, 1), today + 1, 2),
            _ => None,
        },
        // The last week of the trip, the last three weeks of November, or the last week in June.
        "last"
            if w.at(i + 2) == "of" && unit(next).is_some()
                || unit(w.at(i + 2)).is_some() && w.at(i + 3) == "of" =>
        {
            None
        }
        "last"
            if matches!(w.at(i + 2), "in" | "before" | "after")
                && [3, 3 + (w.at(i + 3) == "the") as usize]
                    .iter()
                    .any(|n| on_calendar(w, i + n, today, None).is_some() || w.month(i + n).is_some()) =>
        {
            None
        }
        "last" | "past" | "previous" => match next {
            "night" => some(today - 1, today, 2),
            "week" if w.at(i) == "past" => some(today - 7, today + 1, 2),
            "month" if w.at(i) == "past" => some(today - 31, today + 1, 2),
            "year" if w.at(i) == "past" => some(today - 366, today + 1, 2),
            "week" => some(monday - 7, monday, 2),
            // On a Sunday, the one before.
            "weekend" => some(monday - 2, monday, 2),
            "month" => some(month(year, this_month as i64 - 1), month(year, this_month as i64), 2),
            "year" => some(month(year - 1, 1), month(year, 1), 2),
            _ if w.weekday(i + 1).is_some() => {
                let day = today - (weekday(today) - w.weekday(i + 1)? - 1).rem_euclid(7) - 1;
                some(day, day + 1, 2)
            }
            // The last three weeks.
            _ => {
                let of = (w.at(i + 2) == "of") as usize;
                let long = w.count(i + 1)?.checked_mul(unit(w.at(i + 2 + of))?)?;
                some(today - long, today + 1, 3 + of)
            }
        },
        // Not on Monday, 4 December.
        "on" if (2..4)
            .any(|n| on_calendar(w, i + n, today, None).is_some_and(|(d, _)| d.end == d.first + 1)) =>
        {
            None
        }
        // On Tuesday of last week.
        "on" if matches!(w.at(i + 2), "of" | "last" | "this") => None,
        "on" => {
            let day = today - (weekday(today) - w.weekday(i + 1)?).rem_euclid(7);
            some(day, day + 1, 2)
        }
        // Since Monday. What did we do Friday? What did Bob say Monday morning?
        _ if w.weekday(i).is_some() => {
            let of_day = ["morning", "afternoon", "evening", "night"].contains(&next);
            let is_name = i > 1 && w.capital[i - 1] || ["black", "good"].contains(&w.before(i, 1));
            let is_time = w.before(i, 1) == "since" || (next.is_empty() || of_day) && !is_name;
            let day = today - (weekday(today) - w.weekday(i)?).rem_euclid(7);
            is_time.then(|| (Days::new(day, day + 1), 1 + of_day as usize))
        }
        // Three weeks ago, a couple of weeks ago.
        _ => {
            let n = w.count(i)?;
            let of = (next == "of") as usize;
            let long = unit(w.at(i + 1 + of))?;
            if w.at(i + 2 + of) != "ago" {
                return None;
            }
            // Nobody counts days or weeks that well.
            let (day, about) = (today - n * long, (n * long / 6).max(long / 2));
            some(day - about, day + about + 1, 3 + of)
        }
    }
}

/// What the words before the days at `i` make of them, such as "the week before", and where these begin.
fn around(w: &Words, i: usize, days: Days, today: Day) -> (Days, usize) {
    let long = days.end - days.first;
    let some = |first: Day, end: Day| Days { first, end, ..days };
    let (one, two, three) = (w.before(i, 1), w.before(i, 2), w.before(i, 3));
    let part = |n: i64, of: i64| some(days.first + long * n / of, days.first + long * (n + 1) / of);
    let unit = unit(two).or(w.weekday(i.wrapping_sub(2)).map(|_| 7));
    match (one, unit) {
        ("before", Some(unit)) => {
            (some(days.first - unit * if two.ends_with('s') { 5 } else { 1 }, days.first), i - 2)
        }
        ("after", Some(unit)) => {
            (some(days.end, days.end + unit * if two.ends_with('s') { 5 } else { 1 }), i - 2)
        }
        // The week of the 4th.
        ("of", Some(7)) if long == 1 => {
            (some(days.first - weekday(days.first), days.first - weekday(days.first) + 7), i - 2)
        }
        // The last three weeks of November, the first two months of 2023.
        ("of" | "in", Some(unit)) if i > 3 && long > unit && w.count(i - 3).is_some() => {
            let some_of = w.count(i - 3).unwrap_or(1) * unit;
            match w.at(i - 4) {
                "last" | "final" => (some((days.end - some_of).max(days.first), days.end), i - 4),
                "first" => (some(days.first, (days.first + some_of).min(days.end)), i - 4),
                _ => (days, i),
            }
        }
        ("of" | "in", Some(7)) if (28..=31).contains(&long) => {
            let n = match three {
                "first" => 0,
                "second" => 1,
                "third" => 2,
                "fourth" => 3,
                "last" | "final" => return (some(days.end - 7, days.end), i - 3),
                _ => return (days, i),
            };
            (some(days.first + 7 * n, days.first + 7 * (n + 1)), i - 3)
        }
        ("early", _) if long > 1 => (part(0, 3), i - 1),
        ("mid", _) if long > 1 => (part(1, 3), i - 1),
        ("late", _) if long > 1 => (part(2, 3), i - 1),
        ("of", _) if long > 1 => match two {
            "beginning" | "start" => (part(0, 3), i - 2),
            "middle" => (part(1, 3), i - 2),
            "end" => (part(2, 3), i - 2),
            _ => (days, i),
        },
        ("before", _) => (some(days.first - long.max(14), days.first), i - 1),
        // After May, but on 3 May or after.
        ("after", _) if long > 1 => (some(days.end, days.end + long.max(14)), i - 1),
        ("after", _) => (some(days.first, days.end + 14), i - 1),
        ("since", _) => (some(days.first, days.end.max(today + 1)), i - 1),
        _ => (days, i),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// All days that a question names on Thursday, 28 December 2023, the way `2023-12-04..2023-12-05` says it. A star
    /// means that it may be a year earlier.
    fn told(question: &str) -> String {
        told_on(day(2023, 12, 28).unwrap(), question)
    }
    fn told_on(today: Day, question: &str) -> String {
        let one = |d: Days| {
            let star = if d.any_year { "*" } else { "" };
            let last = if d.end == d.first + 1 { String::new() } else { format!("..{}", written(d.end)) };
            format!("{}{last}{star}", written(d.first))
        };
        named(question, today).into_iter().map(one).collect::<Vec<_>>().join(" ")
    }

    #[test]
    fn counts_days() {
        let mut last = None;
        for d in -800_000..800_000 {
            let (y, m, n) = date(d);
            assert!((1..=12).contains(&m) && (1..=31).contains(&n));
            assert_eq!(day(y, m, n), Some(d));
            assert!(last < Some((y, m, n)));
            last = Some((y, m, n));
        }
        assert_eq!((day(1970, 1, 1), day(2024, 2, 29), day(2023, 2, 29)), (Some(0), Some(19_782), None));
        assert_eq!((weekday(0), written(19_782).as_str()), (3, "2024-02-29"));
    }

    #[test]
    fn knows_days_on_a_calendar() {
        for (question, days) in [
            ("What was Sam doing on December 4, 2023?", "2023-12-04"),
            ("what did I do on the 4th of December", "2023-12-04*"),
            ("Why did Jolene get the new plant on 30 August, 2023?", "2023-08-30"),
            ("What happened December 31st?", "2022-12-31*"),
            ("what broke on 2023-12-04?", "2023-12-04"),
            ("what broke at 2023-12-04T10:30?", "2023-12-04"),
            ("what is in log-2023-12-04.txt?", "2023-12-04"),
            ("What did we do on may 3?", "2023-05-03*"),
            ("What did we do on Dec. 4?", "2023-12-04*"),
            ("When did we go there in may?", "2023-05-01..2023-06-01*"),
            ("all of 2023-11", "2023-11-01..2023-12-01"),
            ("What did Dave open in May 2023?", "2023-05-01..2023-06-01"),
            ("When did Melanie go camping in June?", "2023-06-01..2023-07-01*"),
            ("Who came in 2022?", "2022-01-01..2023-01-01"),
            ("Where was she during the last week of August 2023?", "2023-08-25..2023-09-01"),
            ("Which country in the second week of November?", "2023-11-08..2023-11-15*"),
            ("What did John do the week before August 3, 2023?", "2023-07-27..2023-08-03"),
            ("the weekend after 3 August 2023", "2023-08-04..2023-08-11"),
            ("What did we fix in late November?", "2023-11-21..2023-12-01*"),
            ("What changed between April 5 and May 2, 2023?", "2023-04-05..2023-05-03"),
            ("What changed between November and January?", "2022-11-01..2023-02-01*"),
            ("from 3 March 2023 to 5 March 2023", "2023-03-03..2023-03-06"),
            ("the fairs in March and April", "2023-03-01..2023-04-01* 2023-04-01..2023-05-01*"),
            ("What had he learned as of 5 June 2023?", "2023-06-05"),
            ("What did we do after 3 March 2023?", "2023-03-03..2023-03-18"),
            ("What did we do before 3 March 2023?", "2023-02-17..2023-03-03"),
            ("What have we fixed since October?", "2023-10-01..2023-12-29*"),
            ("What had I saved by early June, and until 4 July?", ""),
            ("from 3 March until 4 July", "2023-03-03..2023-07-05*"),
            ("on February 30", ""),
            ("What did we do at the end of march?", "2023-03-21..2023-04-01*"),
            ("what did we do in early march", "2023-03-01..2023-03-11*"),
            ("Who came in the first week of may?", "2023-05-01..2023-05-08*"),
            ("in march we moved, where to?", "2023-03-01..2023-04-01*"),
            ("in may i bought a bike, which one?", "2023-05-01..2023-06-01*"),
            ("in april and may", "2023-04-01..2023-05-01* 2023-05-01..2023-06-01*"),
            ("what did we do between march and may?", "2023-03-01..2023-06-01*"),
            ("from january through march", "2023-01-01..2023-04-01*"),
            ("what about the march 5 meeting?", "2023-03-05*"),
            ("may 5 meeting notes", "2023-05-05*"),
            ("What did we do in December last year?", "2022-12-01..2023-01-01"),
            ("What did we do in March of last year?", "2022-03-01..2022-04-01"),
            ("What did we do on March 3 last year?", "2022-03-03"),
            ("What did Anna say in Dec '22?", "2022-12-01..2023-01-01"),
            ("in 2021 and 2022", "2021-01-01..2022-01-01 2022-01-01..2023-01-01"),
            ("between 2021 and 2022", "2021-01-01..2023-01-01"),
            ("What did we do before 2022?", "2021-01-01..2022-01-01"),
            ("What did we do after May 2022?", "2022-06-01..2022-07-02"),
            ("in the last three weeks of November", "2023-11-10..2023-12-01*"),
            ("what did we do on 5\nDecember", "2023-12-05*"),
        ] {
            assert_eq!(told(question), days, "{question}");
        }
    }

    #[test]
    fn knows_days_from_today() {
        for (question, days) in [
            ("What did we do yesterday?", "2023-12-27"),
            ("the day before yesterday", "2023-12-26"),
            ("What did I say this morning?", "2023-12-28"),
            ("What did we fix last week?", "2023-12-18..2023-12-25"),
            ("what did I do last weekend", "2023-12-23..2023-12-25"),
            ("the plan of this week", "2023-12-25..2023-12-29"),
            ("Which books did I read last month?", "2023-11-01..2023-12-01"),
            ("who called last Tuesday", "2023-12-26"),
            ("who called last Thursday", "2023-12-21"),
            ("who called on Thursday", "2023-12-28"),
            ("How much did I spend in the past three weeks?", "2023-12-07..2023-12-29"),
            ("What did I buy 10 days ago?", "2023-12-17..2023-12-20"),
            ("What was the event two weeks ago?", "2023-12-11..2023-12-18"),
            ("Where did Caroline move from 4 years ago?", "2019-04-30..2020-08-29"),
            ("What did we change recently?", "2023-11-28..2023-12-29"),
            ("What did we fix last week in the parser?", "2023-12-18..2023-12-25"),
            ("What did I read last night before bed?", "2023-12-27"),
            ("in the last week of the trip", ""),
            ("who called on Tuesday last week", "2023-12-19"),
            ("who called last week on Tuesday?", "2023-12-19"),
            ("who called on Tuesday of this week?", "2023-12-26"),
            ("who called on Monday, 4 December?", "2023-12-04*"),
            ("What have we done since Monday?", "2023-12-25..2023-12-29"),
            ("What did we do Friday?", "2023-12-22"),
            ("What did Bob say Monday morning?", "2023-12-25"),
            ("over the past couple of days", "2023-12-26..2023-12-29"),
            ("what did we do last\nweek?", "2023-12-18..2023-12-25"),
            ("What did we do last May?", "2023-05-01..2023-06-01*"),
            ("What did we do last December?", "2022-12-01..2023-01-01*"),
            ("What did we do this December?", "2023-12-01..2024-01-01*"),
        ] {
            assert_eq!(told(question), days, "{question}");
        }
    }

    #[test]
    fn takes_nothing_else_for_a_time() {
        for question in [
            "What may I tell May?",
            "How do we march on from here?",
            "How many weeks ago did I attend the sale?",
            "Which port is it, 2023 or 8080?",
            "What did June say about the second draft?",
            "How long does a build last on Monday?",
            "What are the last three things on the list?",
            "Is version 2023.4.1 out? Is 1/2 of it done?",
            "日曜日に何をしましたか。",
            "This may fail on Windows, why?",
            "Let's fix this. May I ask how?",
            "I think this may be a race. How did we solve it?",
            "Which of the 3 may I delete?",
            "Did I say it may 2 times?",
            "Why did only 2 march on?",
            "What did he say in may be the reason",
            "Where is the box from May?",
            "In 2025.2 of PyCharm, what broke?",
            "Why are there 80 functions in 2024 lines of code?",
            "What is ticket ABC-2023-12 about?",
            "What did we use instead of date.today()?",
            "Why was total_today wrong?",
            "What is in src/pages/today.tsx and tests/yesterday_report.py?",
            "Who calls /recently-played with last_week_total?",
            "1) May I use the new API?\n2) May we drop Node 16?",
            "What did we buy on Black Friday?",
            "When is the Friday deploy?",
            "",
        ] {
            assert_eq!(
                told(question),
                if question.contains("Monday") { "2023-12-25" } else { "" },
                "{question}"
            );
        }
    }

    #[test]
    fn a_year_is_that_of_all_days_before_it() {
        for (question, days) in [
            ("between April 5 and May 2, 2023", "2023-04-05..2023-05-03"),
            ("between March and May 2023", "2023-03-01..2023-06-01"),
            ("from January to March 2024", "2024-01-01..2024-04-01"),
            ("in March and April 2023", "2023-03-01..2023-04-01 2023-04-01..2023-05-01"),
            (
                "in March, April and May 2023",
                "2023-03-01..2023-04-01 2023-04-01..2023-05-01 2023-05-01..2023-06-01",
            ),
            ("between 28 December and 3 January 2024", "2023-12-28..2024-01-04"),
            ("Where was John between August 11 and August 15 2023?", "2023-08-11..2023-08-16"),
            ("on May 5-7, 2023", "2023-05-05..2023-05-08"),
            ("on 5-7 May 2023", "2023-05-05..2023-05-08"),
            ("between 5 and 7 May 2023", "2023-05-05..2023-05-08"),
            ("on 4 and 5 December 2023", "2023-12-04..2023-12-06"),
            ("the fair of 5 to 7 June", "2026-06-05..2026-06-08*"),
            ("in May and last year", "2026-05-01..2026-06-01* 2025-01-01..2026-01-01"),
        ] {
            assert_eq!(told_on(day(2026, 12, 29).unwrap(), question), days, "{question}");
        }
    }

    #[test]
    fn goes_back_whole_years() {
        let back = |d: &str, n: i64| {
            let d = named(d, day(2020, 3, 5).unwrap())[0].years_before(n);
            d.map(|d| (written(d.first), written(d.end)))
        };
        let of = |a: &str, b: &str| Some((a.to_owned(), b.to_owned()));
        assert_eq!(back("29 February", 1), None);
        assert_eq!(back("29 February", 4), of("2016-02-29", "2016-03-01"));
        assert_eq!(back("in February", 1), of("2019-02-01", "2019-03-01"));
        assert_eq!(back("28 February", 1), of("2019-02-28", "2019-03-01"));
    }

    #[test]
    fn a_log_names_no_time() {
        let log = "[2023-12-28T10:00:01.123Z] error in line 7\n".repeat(5);
        assert_eq!(told(&format!("Why does this fail?\n{log}")), "");
        assert_eq!(
            told("What did I say yesterday? Yesterday, or was it last week?"),
            "2023-12-27 2023-12-18..2023-12-25"
        );
    }

    #[test]
    fn knows_who_asks_only_for_a_time() {
        for question in [
            "What did we work on yesterday?",
            "What did we do last week?",
            "Please continue with what we did yesterday.",
            "What did we change in the last ten days?",
            "Hi! What happened on 4 December?",
            "What did we speak about yesterday?",
            "Do you recall what we agreed on Monday?",
        ] {
            assert!(only_names_a_time(question), "{question}");
        }
        for question in [
            "Did the unit tests pass today?",
            "What did we do?",
            "Why is the build red since yesterday?",
            "What did I pay for the boat last week?",
            "",
        ] {
            assert!(!only_names_a_time(question), "{question}");
        }
    }
}
