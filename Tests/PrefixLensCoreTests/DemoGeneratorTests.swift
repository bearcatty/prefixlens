import Foundation
import Testing
@testable import PrefixLensCore

@Suite("Demo Generator")
struct DemoGeneratorTests {

    @Test("Generates 18 multi-provider turns covering all 7 RootCauses in SQLite WAL")
    func demoCoverageAndPersistence() async throws {
        let tmp = try TempWorkspace()
        let dbURL = tmp.file("demo.sqlite")

        let traces = try await DemoGenerator.populateDemoDatabase(at: dbURL, reset: true)
        #expect(traces.count == 18)

        let providers = Set(traces.map(\.provider))
        #expect(providers.contains(.anthropic))
        #expect(providers.contains(.openai))
        #expect(providers.contains(.gemini))

        let observedCauses = Set(traces.map(\.diff.rootCause))
        #expect(observedCauses == Set(RootCause.allCases))

        let store = try TraceStore(databaseURL: dbURL)
        let persistedCount = try await store.count()
        #expect(persistedCount == 18)

        // Verify `--reset` replaces cleanly without duplicating
        let rerun = try await DemoGenerator.populateDemoDatabase(at: dbURL, reset: true)
        #expect(rerun.count == 18)
        #expect(try await store.count() == 18)
    }
}
