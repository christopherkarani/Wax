//! What a question to a memory is about. "What did I say about the car?" is about the car, but in a store with little
//! in it, "I said" sets some memory apart just as well, whatever that is about.

/// Words that only ask, as long as nothing else comes before them.
#[rustfmt::skip]
const ASK: &[&str] = &[
    "a", "about", "again", "all", "already", "also", "and", "any", "anything", "are", "been", "before", "can", "could",
    "did", "do", "does", "ever", "everything", "for", "had", "has", "have", "hey", "how", "i", "is", "it", "just", "me",
    "no", "of", "ok", "okay", "on", "once", "please", "regarding", "so", "something", "still", "that", "there", "they",
    "think", "to", "us", "was", "we", "were", "what", "when", "where", "which", "who", "why", "will", "with", "would",
    "you",
];
/// Those that say something to somebody, or keep it in mind. A question with none of these is about what it says.
#[rustfmt::skip]
const TELL: &[&str] = &[
    "agree", "agreed", "decide", "decided", "discuss", "discussed", "know", "mention", "mentioned", "recall", "remember",
    "remind", "said", "say", "speak", "spoke", "spoken", "talk", "talked", "tell", "told",
];

/// Where that begins, in bytes. 0 if no words only ask, or if all of them do.
pub fn subject(question: &str) -> usize {
    let (mut tells, mut at) = (false, 0);
    for word in question.split(|c: char| !c.is_alphanumeric()) {
        let lower = word.to_lowercase();
        if TELL.contains(&&*lower) || lower == "about" {
            tells = true;
        } else if !word.is_empty() && !ASK.contains(&&*lower) {
            return if tells { at } else { 0 };
        }
        at += word.len() + question[at + word.len()..].chars().next().map_or(0, char::len_utf8);
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_what_a_question_is_about() {
        for (question, about) in [
            ("What did I say about the car?", "the car?"),
            ("do you remember what I told you about my passport", "my passport"),
            ("Ok, so what did we decide about the Café?", "the Café?"),
            ("Tell me about Émile", "Émile"),
            ("what about yoga", "yoga"),
            ("Did I ever mention that Priya is allergic?", "Priya is allergic?"),
            ("have we talked about the dog before?", "the dog before?"),
            // They say what they want to know from the first word on, or have nothing else.
            ("What did Ana say about the car?", "What did Ana say about the car?"),
            ("When do I have to pay the rent?", "When do I have to pay the rent?"),
            ("What did I say?", "What did I say?"),
            ("the talk about yoga", "the talk about yoga"),
            ("", ""),
        ] {
            assert_eq!(&question[subject(question)..], about);
        }
    }
}
