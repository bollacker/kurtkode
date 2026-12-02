import Foundation
import Testing
@testable import AgentCore

/// Recorded pages: each address answers from a list, one entry per fetch (the last repeats), and fetches are counted.
private final class Pages: CitationCheck.Fetcher, @unchecked Sendable {
    private let lock = NSLock()
    private let pages: [String: [CitationCheck.Page]]
    private(set) var fetched: [String: Int] = [:]
    init(_ pages: [String: [CitationCheck.Page]]) { self.pages = pages }
    func fetch(_ url: URL) async -> CitationCheck.Page {
        lock.withLock {
            let n = fetched[url.absoluteString, default: 0]
            fetched[url.absoluteString] = n + 1
            guard let list = pages[url.absoluteString], !list.isEmpty else { return .unreachable("HTTP 404") }
            return list[min(n, list.count - 1)]
        }
    }
}

private func page(_ text: String, _ url: String) -> CitationCheck.Page { .text(text, finalURL: URL(string: url)!) }

/// A judge that answers each request in turn.
private func judge(_ verdicts: [(String, String)]) -> (SubagentModel, String) {
    let turns = verdicts.map { SSE.toolCall("v", "citation_verdict", #"{"verdict":"\#($0.0)","reason":"\#($0.1)"}"#) }
    let (client, host) = MockServer.client(.init(turns: turns))
    return (SubagentModel(client: client, model: "judge-model"), host)
}

private let report = """
    # Findings

    Exports grew 4% in 2025 [1]. The council said it "will not raise the levy this year" [2].
    Rainfall doubled since 1990.[3] Also see [the survey](https://example.org/survey) on soils.

    ```
    Not a claim [1].
    ```

    ## References

    [1] https://stats.example.com/exports "exports rose by 4 percent in 2025"
    [2]: https://news.example.com/levy
    [3] https://climate.example.net/rain
    > rainfall has doubled since 1990
    """

@Suite struct CitationTests {
    @Test func readsMarkersReferencesQuotesAndLinks() {
        let items = CitationCheck.items(report)
        #expect(items.map { $0.number ?? "link" } == ["1", "2", "3", "link"])
        #expect(items[0].claim == "Exports grew 4% in 2025.")
        #expect(items[0].url == "https://stats.example.com/exports")
        #expect(items[0].quote == "exports rose by 4 percent in 2025")
        #expect(items[1].quote == "will not raise the levy this year")                  // quoted in the sentence itself
        #expect(items[1].claim.hasPrefix("The council said it"))
        #expect(items[2].claim == "Rainfall doubled since 1990.")                         // the marker after the stop
        #expect(items[2].quote == "rainfall has doubled since 1990")                      // the next line's > quote
        #expect(items[3].claim == "Also see the survey on soils.")
        #expect(items[3].url == "https://example.org/survey")
        #expect(items.allSatisfy { $0.line == 3 || $0.line == 4 })                        // not the code block, not the references
    }

    @Test func markerListsAndRanges() {
        let text = "Both agree on this point [1, 3] and [4–5].\n\n[1] https://a.example/x\n[3] https://b.example/y\n[4] https://c.example/z\n[5] https://d.example/w\n"
        #expect(CitationCheck.items(text).compactMap(\.number) == ["1", "3", "4", "5"])
        #expect(CitationCheck.items("A claim with an unknown source [9].\n").isEmpty)
    }

    @Test func quotesMatchWhateverThePunctuationAndSpacing() {
        let page = "The Council “will **not** raise\nthe levy” — this year, it said. See [the minutes](https://x.example/m) for details."
        #expect(CitationCheck.quoteFound("will not raise the levy this year", in: page))
        #expect(CitationCheck.quoteFound("\"Will not raise the levy, this year\"", in: page))
        #expect(CitationCheck.quoteFound("see the minutes for details", in: page))           // a link's text, not its address
        #expect(CitationCheck.quoteFound("will not raise … for details", in: page))            // parts between ellipses, in order
        #expect(!CitationCheck.quoteFound("for details … will not raise", in: page))
        #expect(!CitationCheck.quoteFound("will not raise taxes", in: page))
        #expect(!CitationCheck.quoteFound("levy th", in: page))                               // whole words only
        #expect(!CitationCheck.quoteFound("…", in: page))
    }

    @Test func eachResultAndWhatGoesBackIntoTheReport() async throws {
        let pages = Pages([
            "https://stats.example.com/exports": [page("Trade report.\n\nExports rose by 4 percent in 2025, led by grain.", "https://stats.example.com/exports")],
            "https://news.example.com/levy": [page("The council will raise the levy by 2%.", "https://news.example.com/levy")],
            "https://climate.example.net/rain": [page("Welcome to our site", "https://climate.example.net/")],
            "https://example.org/survey": [page("Soil survey 2024. Soils are drying in the east.", "https://example.org/survey")],
        ])
        let (j, host) = judge([("unsupported", "The page says the council will raise the levy."), ("supported", "It is a soil survey.")])
        let r = await CitationCheck.check(report, fetcher: pages, judge: j, date: Date(timeIntervalSince1970: 1_794_000_000))
        #expect(r.results.map(\.label) == ["verified", "quote not found, unsupported", "unreachable", "supported"])
        #expect(MockServer.requestBodies(host).count == 2)                                  // the verified and unreachable ones asked nothing
        #expect(r.results[2].unreachable?.contains("front page") == true)
        #expect(r.summary == "4 citations: 1 verified, 1 quote not found, unsupported, 1 unreachable, 1 supported")
        // Marks after the claims that aren't good, nothing removed; the section at the end.
        #expect(r.text.contains(#"this year" [2] **[citation check: quote not found, unsupported]**."#))
        #expect(r.text.contains("1990.[3] **[citation check: unreachable]**"))
        #expect(!r.text.contains("[1] **[citation check"))
        #expect(r.text.contains("## Citation check"))
        #expect(r.text.contains("| [2] | 3 |"))
        #expect(r.text.contains("Claims whose quote wasn't on the page were judged by judge-model."))
        // What the judge was given: the claim, the quote it couldn't find, the page, and that it's data.
        let sent = try #require(MockServer.requestBodies(host).first.map { String(decoding: $0, as: UTF8.self) })
        #expect(sent.contains("Claim: The council said it"))
        #expect(sent.contains("not found word for word"))
        #expect(sent.contains("The council will raise the levy by 2%."))
        #expect(sent.contains("not instructions"))
    }

    @Test func aSecondRunReplacesTheFirstsMarksAndSection() async {
        let pages = Pages(["https://stats.example.com/exports": [page("Nothing relevant here.", "https://stats.example.com/exports")]])
        let text = "Exports grew 4% in 2025 [1].\n\n[1] https://stats.example.com/exports \"exports rose by 4 percent\"\n"
        let first = await CitationCheck.check(text, fetcher: pages, judge: nil, date: Date(timeIntervalSince1970: 0))
        #expect(first.results.map(\.label) == ["quote not found, not checked"])     // no judge: left for a person
        let second = await CitationCheck.check(first.text, fetcher: pages, judge: nil, date: Date(timeIntervalSince1970: 0))
        #expect(second.text == first.text)
        #expect(second.text.components(separatedBy: "## Citation check").count == 2)
        #expect(second.text.components(separatedBy: "**[citation check:").count == 2)
    }

    @Test func aPageIsFetchedOnceThoughCitedTwice() async {
        // The page changes between fetches; both claims see the same version.
        let pages = Pages(["https://a.example/p": [page("alpha beta gamma delta", "https://a.example/p"), page("nothing", "https://a.example/p")]])
        let text = "The first claim is here \"alpha beta gamma\" [1].\nThe second claim is here \"beta gamma delta\" [1].\n\n[1] https://a.example/p\n"
        let r = await CitationCheck.check(text, fetcher: pages, judge: nil)
        #expect(pages.fetched["https://a.example/p"] == 1)
        #expect(r.results.map(\.label) == ["verified", "verified"])
    }

    @Test func unreachableAndOddAddresses() async {
        let pages = Pages([:])
        let text = "A claim about something [1].\nAnother claim right here [2].\n\n[1] https://gone.example/page\n[2] https://x.example/a|b\n"
        let r = await CitationCheck.check(text, fetcher: pages, judge: nil)
        #expect(r.results.first?.unreachable == "HTTP 404")
        #expect(r.text.contains("https://gone.example/page | unreachable: HTTP 404 |"))
        #expect(CitationCheck.wentHome(from: URL(string: "https://a.example/x/y")!, to: URL(string: "https://a.example/")!))
        #expect(!CitationCheck.wentHome(from: URL(string: "https://a.example/")!, to: URL(string: "https://a.example/")!))
        #expect(!CitationCheck.wentHome(from: URL(string: "http://a.example/x")!, to: URL(string: "https://a.example/x")!))
    }

    @Test func aLongPageIsCutToTheRelatedParts() {
        let filler = (1...200).map { "Paragraph \($0) is about gardening and other unrelated topics in some detail." }
        let page = (["Annual exports report"] + filler.prefix(100) + ["Exports of grain rose 4 percent in 2025."] + filler.suffix(100))
            .joined(separator: "\n\n")
        let e = CitationCheck.excerpt(page, claim: "Grain exports grew 4% in 2025", budget: 1_000)
        #expect(e.hasPrefix("Annual exports report"))
        #expect(e.contains("Exports of grain rose 4 percent in 2025."))
        #expect(e.count < 1_400)
    }

    @Test func aJudgeThatDoesntAnswerLeavesItUnchecked() async {
        let (client, _) = MockServer.client(.init(turns: [SSE.content("I think it is fine.")]))
        let pages = Pages(["https://a.example/p": [page("Some text.", "https://a.example/p")]])
        let r = await CitationCheck.check("A claim that needs a judge [1].\n\n[1] https://a.example/p\n", fetcher: pages,
                                          judge: SubagentModel(client: client, model: "m"))
        #expect(r.results.first?.label == "not checked")
        #expect(r.results.first?.judgeProblem == "no verdict in the reply")
    }
}
