import Foundation
import Wax

/// Made-up memories to try things with, and questions that do not use their words.
public enum Examples {
    public static let space = "examples"

    public static let memories: [String] = [
        "Priya is allergic to peanuts, so no satay when she comes over.",
        "The rent is due on the first of every month, by bank transfer.",
        "We moved the weekly planning meeting from Monday to Wednesday at ten.",
        "The spare key is under the blue flower pot next to the garage.",
        "Dad's surgery went well and he comes home on Friday.",
        "I prefer short answers without bullet points.",
        "The staging database runs Postgres 16 and is wiped every Sunday night.",
        "Never push to main directly, always open a pull request first.",
        "Tomás speaks Portuguese and Spanish, but his French is rusty.",
        "The car needs new brake pads before the winter.",
        "Our flight to Lisbon leaves at 6:40 in the morning on the 14th.",
        "The Wi-Fi at the cabin is slow, so download the films beforehand.",
        "Mina finished her thesis about the migration of storks.",
        "The dishwasher leaks when the bottom rack is overloaded.",
        "Use four spaces for indentation in the Python code, never tabs.",
        "The dentist said I grind my teeth at night and should wear a guard.",
        "Grandma's soup gets its taste from smoked paprika and a bay leaf.",
        "The customer in Oslo wants invoices in kroner, not in euros.",
        "I switched the login service from sessions to signed tokens.",
        "The hamster is called Biscuit and hides behind the radiator.",
        "Yoga is on Tuesdays and Thursdays at seven, above the bakery.",
        "The old laptop's battery lasts about forty minutes.",
        "Leo wants a telescope for his birthday.",
        "The mortgage rate is fixed until 2031.",
        "Release 3.2 was rolled back because uploads over 2 GB failed.",
        "The neighbours are away until the 20th and asked us to water the plants.",
        "Alerts for the payment service go to Farah at night.",
        "I started running again and did five kilometres without stopping.",
        "The library books have to go back before the end of the month.",
        "The kitchen paint is called Winter Sage, from the shop on Mill Road.",
        "Ravi left the design team and is now a teacher.",
        "The backup of the photos is on the silver drive in the desk drawer.",
        "We decided against a dog because nobody is home during the day.",
        "The API allows 100 requests per minute and answers 429 after that.",
        "Sofia gets carsick unless she sits in the front.",
        "The contract with the cleaning company ends in March.",
        "My passport expires in August next year.",
        "The tests on Windows fail when a path has a space in it.",
        "Coffee after three in the afternoon keeps me awake.",
        "The conference talk was accepted, thirty minutes including questions.",
    ]

    /// The same, ready to be saved. Saving them again changes nothing.
    public static let all = memories.enumerated().map { NewMemory($1, in: space, key: "example \($0)") }

    /// Each with the place in `memories` of what it is about.
    public static let questions: [(String, Int)] = [
        ("what food must I avoid cooking for our guest?", 0),
        ("when do I have to pay for the flat?", 1),
        ("how do I get into the house if I'm locked out?", 3),
        ("how is my father doing after the operation?", 4),
        ("how should you format your replies to me?", 5),
        ("which database version do we test against?", 6),
        ("am I allowed to commit straight to the main branch?", 7),
        ("what repairs does the vehicle need?", 9),
        ("what time do we have to be at the airport for Portugal?", 10),
        ("which currency should the Norwegian client be billed in?", 17),
        ("how does authentication work now?", 18),
        ("what is our pet's name?", 19),
        ("what present should we get for Leo?", 22),
        ("why did we undo the last release?", 24),
        ("who gets called when payments break in the middle of the night?", 26),
        ("what colour are the kitchen walls?", 29),
        ("where can I find copies of our pictures?", 31),
        ("what happens if I call the service too often?", 33),
        ("which travel document do I need to renew?", 36),
        ("why can't I sleep?", 38),
    ]

    /// Any number of made-up memories, always the same ones.
    static func many(_ count: Int) -> [NewMemory] {
        let people = ["Priya", "Tomás", "Mina", "Leo", "Farah", "Ravi", "Sofia", "Jonas", "Aiko", "Omar", "Ingrid", "Kwame"]
        let verbs = ["moved", "fixed", "ordered", "lost", "found", "painted", "sold", "borrowed", "cancelled", "reviewed"]
        let kinds = ["blue", "old", "second", "small", "broken", "expensive", "wooden", "shared", "spare", "French"]
        let things = [
            "bicycle", "invoice", "database", "kitchen table", "contract", "printer", "garden gate", "login page",
            "train ticket", "guitar", "backup drive", "recipe", "microphone", "test suite", "lamp", "passport",
        ]
        let places = ["Lisbon", "the office", "the cabin", "Hamburg", "the cellar", "Nairobi", "the library", "Oslo"]
        let reasons = [
            "because the old one stopped working", "before the visit of the auditors", "after a long discussion",
            "and wants to talk about the costs", "but nobody has checked it yet", "so the plan for spring changes",
        ]
        var state: UInt64 = 7
        func pick(_ from: [String]) -> String {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return from[Int((state >> 33) % UInt64(from.count))]
        }
        return (0..<count).map { i in
            let text = """
                \(pick(people)) \(pick(verbs)) the \(pick(kinds)) \(pick(things)) in \(pick(places)) \
                \(pick(reasons)), number \(i).
                """
            return NewMemory(text, from: i % 3 == 0 ? .agent : .user, in: "project \(i % 20)", thread: "\(i / 50)")
        }
    }
}
