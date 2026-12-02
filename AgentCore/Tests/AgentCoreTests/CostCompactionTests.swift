import Foundation
import Testing
@testable import AgentCore
@testable import KurtkodeCLI

/// CACHING_PLAN.md Phase 2: compacting at a size chosen for cost.
struct CostCompactionTests {
    static let opus = PriceList.Rates(input: 4, output: 20, cacheRead: 0.20, cacheWrite5m: 5, cacheWrite1h: 8)
    static let haiku = PriceList.Rates(input: 0.10, output: 0.50, cacheRead: 0.01, cacheWrite5m: 0.125, cacheWrite1h: 0.20)

    @Test func theCheapestThresholdIsWellBelowAMillionTokenWindow() throws {
        let opus = try #require(ContextBudget.costOptimalThreshold(rates: Self.opus, hourCache: false, fixed: 15_000, limit: 1_000_000))
        let haiku = try #require(ContextBudget.costOptimalThreshold(rates: Self.haiku, hourCache: false, fixed: 15_000, limit: 1_000_000))
        #expect((100_000...200_000).contains(opus) && (80_000...200_000).contains(haiku))
        // An hour's cache writes cost more, so compacting (a write) pays later.
        let hour = try #require(ContextBudget.costOptimalThreshold(rates: Self.opus, hourCache: true, fixed: 15_000, limit: 1_000_000))
        #expect(hour >= opus)
        // A small window's own threshold is already lower: no cap.
        #expect(ContextBudget.costOptimalThreshold(rates: Self.opus, hourCache: false, fixed: 15_000, limit: 128_000) == nil)
        // Free models (local): nothing to optimize.
        #expect(ContextBudget.costOptimalThreshold(rates: .init(input: 0, output: 0, cacheRead: 0, cacheWrite5m: 0, cacheWrite1h: 0),
                                                   hourCache: false, fixed: 15_000, limit: 1_000_000) == nil)
    }

    @Test func theCapLowersTheThresholdOnly() {
        var b = ContextBudget(limit: 1_000_000, outputReserve: 4096)
        #expect(b.compactThreshold == 700_000 - 4096)
        b.costCap = 150_000
        #expect(b.compactThreshold == 150_000)
        b = ContextBudget(limit: 100_000, outputReserve: 4096, costCap: 150_000)
        #expect(b.compactThreshold == 70_000 - 4096)
    }

    @Test func theSessionsGrowthPerStep() {
        func entry(_ prompt: Int, _ i: Int) -> CostEntry {
            var e = CacheLedgerTests.entry(prompt: prompt, read: 0, at: Date(timeIntervalSince1970: Double(i)))
            e.agent = "main"
            return e
        }
        #expect(CacheLedger.meanGrowth([entry(10_000, 0), entry(14_000, 1)]) == nil)        // too few steps
        let steps = [10_000, 14_000, 20_000, 9_000, 15_000].enumerated().map { entry($1, $0) }
        #expect(CacheLedger.meanGrowth(steps) == (4_000 + 6_000 + 6_000) / 3)              // the compaction left out
    }

    @Test func theSettingTakesOffAutoOrASize() throws {
        #expect(RunSettings().compactForCost == "off")
        #expect(SessionRun.tokens("150k") == 150_000 && SessionRun.tokens("90000") == 90_000 && SessionRun.tokens("auto") == nil)
        let o = try CLIOptions.parse(["--compact-at", "200k", "-p", "hi"])
        #expect(o.compactAt == "200k")
        #expect(throws: (any Error).self) { try CLIOptions.parse(["--compact-at", "soon"]) }
    }
}
