import Foundation
import Testing
@testable import T3Notch
@testable import T3NotchCore

@MainActor
@Suite("Agent review")
struct AgentReviewTests {
    private let thread = ThreadShell(
        id: "thread", projectId: "project", title: "Task", modelSelection: ModelSelection(model: "m"),
        status: "failed", latestRunId: "first", latestRunCompletedAt: "2026-07-26T15:00:00Z",
        updatedAt: "2026-07-26T15:00:00Z"
    )

    @Test(arguments: [true, false])
    func failuresStayUntilHandled(keepFinished: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        settings.set(\.keepFinishedUntilReviewed, to: keepFinished)
        settings.set(\.openInDesktopApp, to: false)
        let store = AgentStore(settings: settings, reviewStore: ReviewedCompletionStore(defaults: defaults))
        let profile = EnvironmentProfile(
            environmentID: EnvironmentID("local"), label: "Local", directEndpoint: ServerEndpoint(), source: .local
        )
        await store.applyEnvironmentEvent(.snapshot(EnvironmentSnapshot(
            profile: profile, descriptor: nil, connectionState: .connected,
            shell: ShellSnapshot(snapshotSequence: 1, projects: [], threads: [self.thread])
        )))
        var thread = try #require(store.threads.first)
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
        store.openInT3Code(thread) { _ in false }
        #expect(store.activeThreads == [thread])
        store.openInT3Code(thread) { _ in true }
        #expect(store.activeThreads.isEmpty)
        #expect(!store.awaitsReview(thread))

        thread.latestRunId = "third"
        thread.settledAt = thread.latestRunCompletedAt
        store.threads = [thread]
        #expect(store.activeThreads.isEmpty)
        #expect(!store.awaitsReview(thread))
    }

    @Test func currentFailureStaysDismissedAcrossHistoryRollover() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        let store = AgentStore(settings: settings, reviewStore: ReviewedCompletionStore(defaults: defaults))
        store.markReviewed(thread)
        var completed = thread
        completed.status = "completed"
        for index in 0...400 {
            completed.id = "other-\(index)"
            store.markReviewed(completed)
        }
        let reloaded = AgentStore(settings: settings, reviewStore: ReviewedCompletionStore(defaults: defaults))
        #expect(!reloaded.awaitsReview(thread))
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
