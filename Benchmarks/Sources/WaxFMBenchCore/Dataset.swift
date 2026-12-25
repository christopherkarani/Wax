import Foundation

struct Dataset: Decodable {
    struct Fact: Decodable {
        let id: String
        /// What the user says, in the order the facts are listed.
        let text: String
        /// The part of `text` the model must see to answer.
        let evidence: String
    }

    struct Question: Decodable {
        let id: String
        let category: String
        let question: String
        /// Ids of the facts that answer it; empty when no fact does.
        let gold: [String]
    }

    let facts: [Fact]
    let questions: [Question]
}

/// One exchange of an earlier session.
struct Turn: Codable {
    let id: String
    let user: String
    let assistant: String
}

/// Unrelated turns that fill the store. Half are small talk; half are facts about other people
/// that share words with the questions but never answer them.
struct NoiseGenerator {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func turns(_ count: Int) -> [Turn] {
        (0..<count).map { index in
            let turn = index.isMultiple(of: 2) ? smallTalk() : otherPerson()
            return Turn(id: "noise.\(index)", user: turn.0, assistant: turn.1)
        }
    }

    private mutating func smallTalk() -> (String, String) {
        let task = pick([
            "descale a kettle", "fold a fitted sheet", "sharpen a kitchen knife", "repot a fern",
            "clean a cast iron pan", "write a thank-you note", "back up a phone", "pack a suitcase",
            "remove a coffee stain", "plan a picnic", "patch a bicycle tire", "tie a bow tie",
        ])
        let detail = pick([
            "without special tools", "in ten minutes", "for a beginner", "on a rainy day",
            "before guests arrive", "with things I have at home", "on a small balcony", "in winter",
        ])
        let number = next(900) + 100
        return (
            "How do I \(task) \(detail), now that I have asked \(number) questions?",
            "Start with the simple version: set everything out, take it step by step, and check the result before you finish."
        )
    }

    private mutating func otherPerson() -> (String, String) {
        let name = pick([
            "Priya", "Marcus", "Yuki", "Helena", "Dmitri", "Aisha", "Conor", "Lucia", "Benedikt",
            "Thandiwe", "Oskar", "Mei", "Rafael", "Siobhan", "Emre", "Greta",
        ])
        let relation = pick(["My colleague", "Our neighbor", "My old classmate", "A friend of a friend,", "My cousin"])
        let fact = pick([
            "uses Nano as a code editor", "lives in Graz", "works as an accountant at Fennmoor",
            "drinks tea with honey", "drives a green Fiat Panda", "goes to a gym called Pulse",
            "flies to Porto on April 22", "has a budget of 7,300 euros for a new roof",
            "has a parrot called Mango", "is allergic to strawberries", "wears size 43 shoes",
            "was born on August 9", "plays the trombone", "is learning Finnish",
            "ran a half marathon in 2 hours 10 minutes", "has a dentist called Dr. Baum",
            "studied chemistry in Leipzig", "painted the front door purple", "is afraid of spiders",
            "is reading Middlemarch", "wants to hike in the Pyrenees", "collects stamps",
            "prefers a window seat on planes", "has a daughter at a school called Lindenhof",
        ])
        return ("\(relation) \(name) \(fact).", "Thanks for telling me about \(name).")
    }

    private mutating func pick<T>(_ options: [T]) -> T {
        options[next(options.count)]
    }

    /// SplitMix64, so a seed gives the same store on every machine.
    private mutating func next(_ bound: Int) -> Int {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return Int((value ^ (value >> 31)) % UInt64(bound))
    }
}
