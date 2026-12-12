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

@Test
func salientTermsKeepIdentifiersAndQuotedWordsOnly() {
    let terms = MatchPlan.salientTerms(
        in: "rv status keeps telling me 'rvd is down'. Should I call pipe2 with O_CLOEXEC from RVDomain?"
    )
    #expect(terms.isSuperset(of: ["rvd", "down", "pipe2", "o_cloexec", "cloexec", "rvdomain"]))
    #expect(!terms.contains("status"))
    // Parts of a joined identifier count only when they are identifiers too
    // (`CLOEXEC` is; `drop` and `fp` are not).
    let joined = MatchPlan.salientTerms(in: "adversarial-fp.md stash-drop deny")
    #expect(joined.contains("stash-drop"))
    #expect(!joined.contains("drop"))
    #expect(!joined.contains("deny"))
    #expect(!terms.contains("is"))
    #expect(!terms.contains("o"))
}

@Test
func salientTermRerankLiftsTheResultNamingRareTerms() {
    func result(_ id: UInt64, _ score: Float, _ text: String) -> SearchResponse.Result {
        SearchResponse.Result(frameId: id, score: score, previewText: text, sources: [.text])
    }
    let results = [
        result(1, 3.0, "rv rule: every MCP server change needs a test"),
        result(2, 2.9, "rv rule: MCP server docs live in skills"),
        result(3, 2.8, "rv rule: MCP clients reuse the broker"),
        result(4, 1.6, "Over SSH, start the MCP HTTP server with Popen; the LaunchAgent takes over at login"),
    ]
    let terms = MatchPlan.salientTerms(in: "From SSH, how do I start the MCP HTTP server LaunchAgent?")
    let reranked = UnifiedRanking.salientTermRerank(
        results: results,
        salientTerms: terms,
        texts: [:],
        maxWindow: 10
    )
    #expect(reranked.first?.frameId == 4)
    // A term every result shares (mcp) moves little on its own.
    #expect(reranked.map(\.frameId).suffix(3) == [1, 2, 3])
    #expect(UnifiedRanking.salientTermRerank(results: results, salientTerms: [], texts: [:], maxWindow: 10) == results)
}
