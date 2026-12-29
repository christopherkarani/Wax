//! The time that a question names, such as "What did I do on 4 December?" or "yesterday". The texts of memories seldom
//! say when they were said, so the words alone find nothing.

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
}
impl Days {
    fn new(first: Day, end: Day) -> Self {
        Self { first, end, any_year: false }
    }
    /// The same days a year earlier.
    pub fn a_year_before(self) -> Self {
        let back = |day: Day| {
            let (year, month, of_month) = date(day);
            self::day(year - 1, month, of_month).unwrap_or(day - 365)
        };
        Self { first: back(self.first), end: back(self.end), ..self }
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

struct Words<'a> {
    all: Vec<&'a str>,
    /// Whether nothing but a hyphen or a slash is between a word and the next.
    joined: Vec<bool>,
}
impl<'a> Words<'a> {
    fn new(lower: &'a str) -> Self {
        let mut words = Self { all: Vec::new(), joined: Vec::new() };
        let mut rest = lower;
        while let Some(start) = rest.find(char::is_alphanumeric) {
            rest = &rest[start..];
            let end = rest.find(|c: char| !c.is_alphanumeric()).unwrap_or(rest.len());
            words.all.push(&rest[..end]);
            rest = &rest[end..];
            let mut next = rest.chars();
            let joined =
                matches!(next.next(), Some('-' | '/')) && next.next().is_some_and(char::is_alphanumeric);
            words.joined.push(joined);
        }
        words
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
        let year = (w.len() == 4).then(|| w.parse().ok()).flatten()?;
        (1970..2200).contains(&year).then_some(year)
    }
    /// 4, or 4th.
    fn of_month(&self, i: usize) -> Option<u32> {
        let w = self.at(i);
        let w = ["st", "nd", "rd", "th"].iter().find_map(|end| w.strip_suffix(end)).unwrap_or(w);
        let n = (w.len() <= 2).then(|| w.parse().ok()).flatten()?;
        (1..=31).contains(&n).then_some(n)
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

/// All days that a question names, as somebody says it who asks on the day `today`. Only in English, except for days
/// such as 2026-12-28.
pub(crate) fn named(question: &str, today: Day) -> Vec<Days> {
    let lower = question.to_ascii_lowercase();
    let w = Words::new(&lower);
    // The days, and the words that say so.
    let mut all: Vec<(Days, usize, usize)> = Vec::new();
    let mut i = 0;
    while i < w.all.len() {
        let is_first = all.is_empty();
        match on_calendar(&w, i, today, is_first).or_else(|| from_today(&w, i, today)) {
            Some((days, words)) => {
                let (days, first) = around(&w, i, days, today);
                all.push((days, first, i + words));
                i += words;
            }
            None => i += 1,
        }
    }
    // From one to another.
    let mut some: Vec<(Days, usize, usize)> = Vec::new();
    for (days, first, end) in all {
        if let Some((before, begin, until)) = some.last_mut() {
            let between = (w.before(*begin, 1), w.at(*until));
            let is_one = *until + 1 == first
                && matches!(between, ("between", "and") | ("from", "to" | "till" | "until" | "through"));
            if is_one {
                let mut days = days;
                // From November to January.
                while days.end <= before.first && days.any_year {
                    before.first = before.a_year_before().first;
                }
                days.first = before.first;
                days.any_year &= before.any_year;
                if days.first < days.end {
                    (*before, *until) = (days, end);
                    continue;
                }
            }
        }
        // Whatever was so by then may have been said long before.
        if !matches!(w.before(first, 1), "by" | "until" | "till") {
            some.push((days, first, end));
        }
    }
    some.into_iter().map(|s| s.0).collect()
}

/// A date at the word `i`, and how many words it takes.
fn on_calendar(w: &Words, i: usize, today: Day, is_first: bool) -> Option<(Days, usize)> {
    let one = |day: Day| Days::new(day, day + 1);
    // Without a year it is the last time that there was such a day.
    let of_day = |year: Option<i64>, month: u32, of_month: u32| -> Option<Days> {
        match year {
            Some(year) => day(year, month, of_month).map(one),
            None => (0..8)
                .filter_map(|back| day(date(today).0 - back, month, of_month))
                .find(|d| *d <= today)
                .map(|d| Days { any_year: true, ..one(d) }),
        }
    };
    if let Some(year) = w.year(i) {
        let part = |i: usize, most: u32| w.at(i).parse().ok().filter(|n: &u32| (1..=most).contains(n));
        if w.joined[i] && w.at(i + 1).len() == 2 {
            let month = part(i + 1, 12)?;
            if w.joined[i + 1] {
                return Some((one(day(year, month, part(i + 2, 31)?)?), 3));
            }
            return Some((whole(year, month), 2));
        }
        let is_named = matches!(w.before(i, 1), "in" | "during" | "of" | "since" | "year" | "early" | "late");
        return is_named.then(|| (Days::new(month(year, 1), month(year + 1, 1)), 1));
    }
    if let Some(n) = w.of_month(i) {
        // 4 December, 4th of December.
        let of = (w.at(i + 1) == "of") as usize;
        let at = i + 1 + of;
        let m = w.month(at)?;
        let year = w.year(at + 1);
        return Some((of_day(year, m, n)?, 2 + of + year.is_some() as usize));
    }
    let m = w.month(i)?;
    let the = (w.at(i + 1) == "the") as usize;
    if let Some(n) = w.of_month(i + 1 + the) {
        let year = w.year(i + 2 + the);
        return Some((of_day(year, m, n)?, 2 + the + year.is_some() as usize));
    }
    let of = (w.at(i + 1) == "of") as usize;
    if let Some(year) = w.year(i + 1 + of) {
        return Some((whole(year, m), 2 + of));
    }
    // Alone it may be a name, or not a month at all, as in "it may".
    let before = w.before(i, 1);
    let is_time = matches!(
        before,
        "in" | "of"
            | "during"
            | "since"
            | "until"
            | "till"
            | "by"
            | "before"
            | "after"
            | "last"
            | "this"
            | "early"
            | "late"
            | "mid"
            | "from"
            | "between"
            | "around"
    );
    let goes_on = !is_first && matches!(before, "and" | "or" | "to" | "through");
    (is_time || goes_on).then(|| {
        let year = date(today).0;
        let days = Some(whole(year, m)).filter(|d| d.first <= today).unwrap_or_else(|| whole(year - 1, m));
        (Days { any_year: true, ..days }, 1)
    })
}

fn whole(year: i64, m: u32) -> Days {
    Days::new(month(year, m as i64), month(year, m as i64 + 1))
}

/// A time that is said from today, such as "yesterday", at the word `i`, and how many words it takes.
fn from_today(w: &Words, i: usize, today: Day) -> Option<(Days, usize)> {
    let monday = today - weekday(today);
    let (year, this_month, _) = date(today);
    let next = w.at(i + 1);
    let some = |first: Day, end: Day, words: usize| Some((Days::new(first, end), words));
    match w.at(i) {
        "today" | "tonight" => some(today, today + 1, 1),
        "yesterday" => some(today - 1, today, 1),
        "recently" | "lately" => some(today - 14, today + 1, 1),
        "other" if next == "day" && w.before(i, 1) == "the" => some(today - 14, today + 1, 2),
        "this" => match next {
            "morning" | "afternoon" | "evening" => some(today, today + 1, 2),
            "week" | "weekend" => some(monday, today + 1, 2),
            "month" => some(month(year, this_month as i64), today + 1, 2),
            "year" => some(month(year, 1), today + 1, 2),
            _ => None,
        },
        // The last week of June.
        "last" if matches!(w.at(i + 2), "of" | "in" | "before" | "after") => None,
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
                let long = w.count(i + 1)?.checked_mul(unit(w.at(i + 2))?)?;
                some(today - long, today + 1, 3)
            }
        },
        "on" => {
            let day = today - (weekday(today) - w.weekday(i + 1)?).rem_euclid(7);
            some(day, day + 1, 2)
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
        ("before", _) => (some(days.first - 14, days.first), i - 1),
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
        let one = |d: Days| {
            let star = if d.any_year { "*" } else { "" };
            let last = if d.end == d.first + 1 { String::new() } else { format!("..{}", written(d.end)) };
            format!("{}{last}{star}", written(d.first))
        };
        named(question, day(2023, 12, 28).unwrap()).into_iter().map(one).collect::<Vec<_>>().join(" ")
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
            ("What did we change recently?", "2023-12-14..2023-12-29"),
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
            "",
        ] {
            assert_eq!(
                told(question),
                if question.contains("Monday") { "2023-12-25" } else { "" },
                "{question}"
            );
        }
    }
}
