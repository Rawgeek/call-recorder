import CallRecorderCore
import Foundation
import Testing
@testable import CallRecorderApp

@Suite("Speaker review call choices")
struct SpeakerReviewCallChoiceTests {
    @Test("all fifty named calls have a date before their timeline is opened")
    func olderNamedCallsKeepTheirDates() {
        let calls = (0..<50).map { index in
            RecentCallSummary(
                id: CallID(rawValue: UUID()),
                startedAt: Date(timeIntervalSince1970: 1_800_000_000 - Double(index * 3_600)),
                endedAt: nil,
                status: .ready,
                participantNames: [],
                hasTranscript: true,
                unresolvedSpeakerCount: 0
            )
        }

        let dates = AppModel.speakerReviewDates(for: calls)

        #expect(dates.count == 50)
        for call in calls {
            #expect(dates[call.id] == call.startedAt)
        }
    }

    @Test("an empty chooser has no stale dates")
    func emptyCallListClearsDates() {
        #expect(AppModel.speakerReviewDates(for: []).isEmpty)
    }

    @Test("a fully named call keeps the timeline loaded for it")
    func loadedCallSurvivesARefreshOfTheWaitingCalls() {
        let openCall = CallID(rawValue: UUID())
        let waitingCall = CallID(rawValue: UUID())
        let loaded: [CallID: Int] = [openCall: 4, waitingCall: 2]
        let refreshed: [CallID: Int] = [waitingCall: 3]

        let merged = AppModel.mergedSpeakerCallData(
            keeping: loaded,
            refreshed: refreshed,
            refreshedCalls: [waitingCall],
            listedCalls: [openCall, waitingCall]
        )

        #expect(merged[openCall] == 4)
        #expect(merged[waitingCall] == 3)
    }

    @Test("a refreshed call with no reading does not keep its old timeline")
    func refreshRemovesAFailedRead() {
        let openCall = CallID(rawValue: UUID())
        let merged = AppModel.mergedSpeakerCallData(
            keeping: [openCall: 4],
            refreshed: [:],
            refreshedCalls: [openCall],
            listedCalls: [openCall]
        )

        #expect(merged.isEmpty)
    }

    @Test("a call that left the chooser leaves no cached read behind")
    func closedCallIsDropped() {
        let oldCall = CallID(rawValue: UUID())
        let openCall = CallID(rawValue: UUID())
        let merged = AppModel.mergedSpeakerCallData(
            keeping: [oldCall: 4, openCall: 2],
            refreshed: [:],
            refreshedCalls: [],
            listedCalls: [openCall]
        )

        #expect(merged[openCall] == 2)
        #expect(merged[oldCall] == nil)
    }

    @Test("a named voice keeps its samples when the review list refreshes")
    func namedVoiceKeepsItsSamples() {
        let kept = SpeakerClusterID(rawValue: UUID())
        let refreshed = SpeakerClusterID(rawValue: UUID())
        let merged = AppModel.mergedSpeakerVoiceData(
            keeping: [kept: "samples", refreshed: "old samples"],
            keptClusters: [kept],
            refreshed: [refreshed: "new samples"]
        )

        #expect(merged[kept] == "samples")
        #expect(merged[refreshed] == "new samples")
    }
}
