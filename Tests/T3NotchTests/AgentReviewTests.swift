import Foundation
import Testing
@testable import T3Notch
import T3NotchCore

@MainActor
@Suite("Agent review")
struct AgentReviewTests {
    private let thread = ThreadShell(
        id: "thread", projectId: "project", title: "Task", modelSelection: ModelSelection(model: "m"),
        status: "failed", latestRunId: "first", latestRunCompletedAt: "2026-07-26T15:00:00Z",
        updatedAt: "2026-07-26T15:00:00Z"
    )

    @Test(arguments: [true, false])
    func failuresStayUntilHandled(keepFinished: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.set(\.keepFinishedUntilReviewed, to: keepFinished)
        let store = AgentStore(settings: settings, reviewStore: ReviewedCompletionStore(defaults: defaults))
        var thread = self.thread
        store.threads = [thread]
        #expect(store.activeThreads == [thread])
        #expect(store.awaitsReview(thread))

        store.markReviewed(thread)
        #expect(store.activeThreads.isEmpty)
        #expect(!store.awaitsReview(thread))

        thread.latestRunId = "second"
        thread.lastVisitedAt = thread.latestRunCompletedAt
        store.threads = [thread]
        #expect(store.activeThreads == [thread])
        #expect(store.awaitsReview(thread))
        store.openInT3Code(thread)
        #expect(store.activeThreads.isEmpty)
        #expect(!store.awaitsReview(thread))

        thread.latestRunId = "third"
        thread.settledAt = thread.latestRunCompletedAt
        store.threads = [thread]
        #expect(store.activeThreads.isEmpty)
        #expect(!store.awaitsReview(thread))
    }

    @Test func completedRunsRespectPreferenceAndVisits() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let store = AgentStore(settings: settings, reviewStore: ReviewedCompletionStore(defaults: defaults))
        var thread = self.thread
        thread.status = "completed"
        store.threads = [thread]
        settings.set(\.keepFinishedUntilReviewed, to: false)
        #expect(store.activeThreads.isEmpty)
        settings.set(\.keepFinishedUntilReviewed, to: true)
        #expect(store.activeThreads == [thread])
        thread.lastVisitedAt = thread.latestRunCompletedAt
        store.threads = [thread]
        #expect(store.activeThreads.isEmpty)
        #expect(!store.awaitsReview(thread))
    }
}
