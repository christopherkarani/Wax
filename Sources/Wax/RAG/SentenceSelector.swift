import Foundation

/// A small linear model that says which recalled sentences are worth their tokens.
///
/// A reranker gives "I'm off to have dinner with friends from the gym" the same low score as
/// "Wow, that's great!" when neither repeats the question's words. This model also looks at what a
/// sentence says: how rare its words are, whether it states something about the speaker, names,
/// numbers and times, or only reacts. It reads English.
///
/// Trained by `Benchmarks/scripts/sentence_selector.py`; the features here must match that file.
package struct SentenceSelector: Sendable {
    package struct Memory: Sendable {
        package var speaker: String
        package var sentences: [String]
        /// The reranker's score (a logit) for the whole memory, and for each sentence, each read
        /// after the message before it.
        package var score: Double
        package var sentenceScores: [Double]

        package init(speaker: String, sentences: [String], score: Double, sentenceScores: [Double]) {
            precondition(sentences.count == sentenceScores.count, "one score per sentence")
            self.speaker = speaker
            self.sentences = sentences
            self.score = score
            self.sentenceScores = sentenceScores
        }
    }

    package var bias: Double
    package var weights: [Double]

    package init(bias: Double, weights: [Double]) {
        precondition(weights.count == Self.featureCount, "one weight per feature")
        self.bias = bias
        self.weights = weights
    }

    /// Scores from 0 to 1 for every sentence of `memories`, which are in retrieval order.
    package func scores(question: String, memories: [Memory]) -> [[Float]] {
        Self.features(question: question, memories: memories).map { rows in
            rows.map { row in
                let sum = zip(row, weights).reduce(bias) { $0 + $1.0 * $1.1 }
                return Float(1 / (1 + exp(-min(30, max(-30, sum)))))
            }
        }
    }

    /// Whether `texts` read like English, going by how many of its commonest words they use.
    package static func readsEnglish(_ texts: [String]) -> Bool {
        var words = 0
        var common = 0
        for text in texts {
            for word in text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" && $0 != "’" }) {
                words += 1
                if stopwords.contains(String(word)) { common += 1 }
            }
        }
        return words == 0 || common * 100 >= words * 15
    }

    // MARK: - Features

    static let featureCount = 17
    private static let largestLogit = log((1 - 1e-6) / 1e-6)

    static func features(question: String, memories: [Memory]) -> [[[Double]]] {
        var documentCounts: [String: Int] = [:]
        for memory in memories {
            for word in contentWords(memory.sentences.joined(separator: " ")) {
                documentCounts[word, default: 0] += 1
            }
        }
        let questionWords = contentWords(question)
        func bounded(_ logit: Double) -> Double { min(largestLogit, max(-largestLogit, logit)) }

        return memories.enumerated().map { rank, memory in
            memory.sentences.enumerated().map { index, sentence in
                let raw = tokens(sentence)
                let words = raw.map { $0.lowercased() }
                let count = Double(max(1, words.count))
                let content = contentWords(sentence).filter { $0.count > 2 && !reactions.contains($0) }
                // Added in a fixed order, so that equal inputs give equal bits.
                let information = content.map { documentCounts[$0] ?? 1 }.sorted().reduce(0.0) {
                    $0 + log(Double(memories.count + 1) / Double($1))
                }
                let names = zip(raw, words).dropFirst().filter { raw, word in
                    raw.first?.isUppercase == true && !firstPerson.contains(word)
                }.count
                func share(_ flag: Bool) -> Double { flag ? 1 : 0 }
                return [
                    min(3, information / 20),
                    information / count / 3,
                    log(count),
                    share(sentence.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")),
                    share(words.contains(where: secondPerson.contains)),
                    share(words.contains(where: firstPerson.contains)),
                    Double(words.count(where: reactions.contains)) / count,
                    Double(min(3, names)),
                    share(sentence.contains(where: \.isNumber)),
                    share(words.contains { times.contains($0) }),
                    share(words.contains(where: isPast)),
                    Double(questionWords.intersection(content).count) / Double(max(1, questionWords.count)),
                    share(questionWords.contains(memory.speaker.lowercased())),
                    share(index == 0),
                    log(Double(rank + 1)),
                    bounded(memory.score),
                    bounded(memory.sentenceScores[index]),
                ]
            }
        }
    }

    /// Runs of ASCII letters, digits and apostrophes.
    private static func tokens(_ text: String) -> [String] {
        text.split { character in
            !(character.isASCII && (character.isLetter || character.isNumber)) && character != "'" && character != "’"
        }.map { $0.replacingOccurrences(of: "’", with: "'") }
    }

    private static func contentWords(_ text: String) -> Set<String> {
        let words = text.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }.map(String.init)
        return Set(words).subtracting(stopwords)
    }

    private static func isPast(_ word: String) -> Bool {
        word.split(separator: "'").contains { part in
            (part.count >= 4 && part.hasSuffix("ed")) || pastVerbs.contains(String(part))
        }
    }

    private static func set(_ words: String) -> Set<String> {
        Set(words.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    private static let stopwords = set("""
        a an and are as at be been but by did do does for from had has have he her his i in is it its of on or \
        she that the their they this to was were what when where which who will with you your
        """)
    private static let reactions = set("""
        wow great awesome amazing cool nice glad love lovely thanks thank congrats congratulations sounds sound good \
        fantastic wonderful definitely totally absolutely yeah yep sure inspiring proud luck hope excited exciting happy \
        true agree right really hey hi hello bye soon take care talk later incredible impressive perfect welcome
        """)
    private static let firstPerson = set("i my we our i'm i've me i'd we're i'll we've mine")
    private static let secondPerson = set("you your you're you've yours you'd")
    private static let times = set("""
        yesterday last week month year years ago tomorrow next today since tonight weekend \
        monday tuesday wednesday thursday friday saturday sunday
        """)
    private static let pastVerbs = set("went got bought made took started had was were been gave saw met won lost")
}
