import Testing
@testable import Wax

@Test
func matchPlanANDQuotesNormalizedTokens() {
    let plan = MatchPlan.plan(query: "Swift actors")
    #expect(plan?.primaryMatch == "\"swift\" \"actors\"")
    #expect(plan?.fallbackMatch == "\"swift\" OR \"actors\"")
    #expect(plan?.tokenCount == 2)
}

@Test
func matchPlanSingleTokenHasNoORFallback() {
    let plan = MatchPlan.plan(query: "Swift")
    #expect(plan?.primaryMatch == "\"swift\"")
    #expect(plan?.fallbackMatch == nil)
    #expect(plan?.tokenCount == 1)
}

@Test
func matchPlanStopwordsAndOperatorsAloneAreEmpty() {
    #expect(MatchPlan.plan(query: "what is the date") == nil)
    #expect(MatchPlan.plan(query: "AND OR NOT NEAR") == nil)
    #expect(MatchPlan.plan(query: "   ") == nil)
}

@Test
func matchPlanKeepsHyphenatedIdentifierAsToken() {
    let tokens = MatchPlan.tokens(from: "qx7m-ishi-qa")
    #expect(tokens.contains("qx7m-ishi-qa"))
    #expect(tokens.contains("ishi"))
    let plan = MatchPlan.plan(query: "qx7m-ishi-qa")
    #expect(plan?.primaryMatch.contains("qx7m-ishi-qa") == true)
    #expect(plan?.fallbackMatch?.contains(" OR ") == true)
}

@Test
func matchPlanKeepsHyphenatedQuotedPhraseTogether() {
    let plan = MatchPlan.plan(query: #"What is "foo-bar"?"#)
    #expect(plan?.primaryMatch.contains(#""foo-bar""#) == true)
    #expect(plan?.primaryMatch.contains(#""foo-bar foo bar""#) == false)
    #expect(MatchPlan.normalizedQuotedPhrases(from: #""foo-bar""#) == ["foo-bar"])
}

@Test
func matchPlanTreatsFTSPunctuationAsLiteralTokens() {
    let plan = MatchPlan.plan(query: #"task:(F076) NEAR(unclosed "quote""#)
    let primary = plan?.primaryMatch ?? ""
    #expect(primary.contains("\"task\""))
    #expect(primary.contains("\"f076\""))
    #expect(primary.contains("\"unclosed\""))
    #expect(primary.contains("\"quote\""))
    #expect(primary.contains("NEAR") == false)
}

@Test
func matchPlanTreatsControlCharactersAsSeparators() throws {
    for query in ["abc\u{0}def", "\"abc\u{0}def\"", "abc\u{7}def\u{1B}"] {
        let plan = try #require(MatchPlan.plan(query: query))
        let expressions: [String] = [plan.primaryMatch] + (plan.fallbackMatch.map { [$0] } ?? [])
        for expression in expressions {
            #expect(!expression.unicodeScalars.contains { $0.properties.generalCategory == .control })
        }
        #expect(plan.primaryMatch.contains("\"abc\""))
        #expect(plan.primaryMatch.contains("\"def\""))
    }
    #expect(MatchPlan.plan(query: "\u{0}") == nil)
}

// MARK: - Long queries keep their specific terms

@Test
func matchPlanShortQueryKeepsEveryTokenInOrder() {
    let tokens = MatchPlan.tokens(from: "Why does RVDomain reject pipe2 here")
    #expect(tokens == ["why", "does", "rvdomain", "reject", "pipe2", "here"])
}

@Test
func matchPlanLongPromptKeepsIdentifiersErrorsAndPathsPastTheCap() {
    let prompt = """
    Hey, could you please take a look at this for me because something seems really off \
    and I have been stuck on it most of the afternoon now trying many different things \
    with the build and the tests and the server. It crashes in Sources/RVCore/Domain.swift \
    with EPIPE after RVDomain.bind calls pipe2, error: 'broken pipe on write'.
    """
    let tokens = MatchPlan.tokens(from: prompt)
    #expect(tokens.count == 16)
    for term in ["rvdomain", "pipe2", "epipe", "domain", "swift", "rvcore", "broken", "pipe", "write"] {
        #expect(tokens.contains(term), "missing \(term) in \(tokens)")
    }
    // Plain words fill what is left, and the query's order holds.
    #expect(tokens.first == "hey")
    #expect(tokens.firstIndex(of: "rvcore")! < tokens.firstIndex(of: "pipe2")!)
}

@Test
func matchPlanSalienceRecognisesIdentifierShapes() {
    #expect(MatchPlan.isSalient(rawToken: "pipe2", inPathOrQuote: false))
    #expect(MatchPlan.isSalient(rawToken: "RVDomain", inPathOrQuote: false))
    #expect(MatchPlan.isSalient(rawToken: "EPIPE", inPathOrQuote: false))
    #expect(MatchPlan.isSalient(rawToken: "SSH", inPathOrQuote: false))
    #expect(MatchPlan.isSalient(rawToken: "run-hook", inPathOrQuote: false))
    #expect(MatchPlan.isSalient(rawToken: "max_tokens", inPathOrQuote: false))
    #expect(MatchPlan.isSalient(rawToken: "anything", inPathOrQuote: true))
    #expect(!MatchPlan.isSalient(rawToken: "Please", inPathOrQuote: false))
    #expect(!MatchPlan.isSalient(rawToken: "server", inPathOrQuote: false))
    #expect(!MatchPlan.isSalient(rawToken: "2024", inPathOrQuote: false))
}

@Test
func matchPlanSalientChunksFindPathsSymbolsAndQuotedErrors() {
    let text = """
    the run failed again in Tools/rvd/main.swift, see `ssh: connect to host mini port 22` \
    and then RVDomain.init() threw. Nothing else changed.
    """
    let chunks = MatchPlan.salientChunks(in: text)
    #expect(chunks.contains("Tools/rvd/main.swift"))
    #expect(chunks.contains("RVDomain.init"))
    #expect(chunks.contains("ssh"))
    #expect(chunks.contains("22"))
    #expect(!chunks.contains("failed"))
    #expect(!chunks.contains("Nothing"))
}
