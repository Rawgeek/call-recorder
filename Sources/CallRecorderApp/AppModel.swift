import AppKit
import AVFoundation
import CallRecorderCore
import Foundation
import Observation
import ServiceManagement
import OSLog

/// Why a recording started by itself, or why one did not.
extension AppModel {
    static let automaticLogger = Logger(subsystem: "local.callrecorder.app", category: "automatic")
}

struct SpeakerAnalysisIssue: Identifiable {
    let callID: CallID
    let startedAt: Date
    let canRetry: Bool
    let audioAvailable: Bool
    /// Whether this call failed for want of the voice-profile key rather than for a reason of its
    /// own, which is what makes it worth asking about again the moment the key is read.
    let waitedForVoiceIdentity: Bool
    let message: String
    let details: String?
    var id: CallID { callID }

    /// Whether a failed separation failed for want of the voice-profile key.
    ///
    /// The recorded words are what say so: the stage writes its error there, and the identity error
    /// names itself. Asked here rather than inside the loop that builds the list, because the
    /// answer decides whether a call is asked about again on its own, and a wrong answer either
    /// strands the call or starts work nobody asked for.
    static func waitedForVoiceIdentity(details: String?, summary: String?) -> Bool {
        [details, summary]
            .compactMap { $0 }
            .joined(separator: " ")
            .contains("identityUnavailable")
    }
}

/// Something the app has just finished, or has just refused to do, and how to say it.
///
/// Discarding a recording, restoring one, and repairing speakers are all started from the popover,
/// and all of them used to change the surface without a word. This is what those actions leave
/// behind so the popover can say what happened, and it is kept apart from the model so the two
/// rules it owns can be checked without building a window: which half of a message a narrow
/// surface shows, and which actions are news rather than a permanent record.
struct RecoveryNotice: Equatable {
    /// Whether the action was carried out or refused.
    ///
    /// Kept as its own value rather than inferred from the wording. A sentence that says a repair
    /// failed and a sentence that says it worked are both prose, and the first time one is reworded
    /// a guess would put a green tick on a failure.
    enum Outcome: Equatable {
        case done
        case problem
    }

    let message: String
    let outcome: Outcome

    /// The part of the message a narrow surface shows.
    ///
    /// A refusal can carry a redacted technical detail after a blank line, which is what gets copied
    /// into a report. The popover is 360 points wide and shows the reason; the detail stays where it
    /// is complete, in the copied diagnostics and in the Recovery pane's own note.
    var reason: String {
        String(message.prefix(while: { !$0.isNewline }))
    }
}

/// What the last connection check saw, kept so the pane can report an answer rather than a pulse.
enum SpeechEndpointTestState: Equatable {
    case idle
    case testing
    case success(String)
    case failure(String)

    var message: String? {
        switch self {
        case .idle: nil
        case .testing: "Talking to the endpoint…"
        case .success(let summary): summary
        case .failure(let message): message
        }
    }

    var failed: Bool {
        if case .failure = self { return true }
        return false
    }

    var isTesting: Bool { self == .testing }
}

/// What came of asking for a transcript file that the database says a call has.
///
/// Open used to do nothing at all for a call whose file was gone, because the button assumed the
/// file named by the row was there. These are the answers that let the two surfaces say which of
/// those two things happened instead of going quiet.
enum TranscriptFileOutcome: Equatable {
    /// A file already sat under the call's own name, and the row was pointed at it.
    case repointed(URL)
    /// The transcript was written again from the saved text.
    case writtenBack(URL)
    /// The call holds too little speech for a file, which would misrepresent it as transcribed.
    case noSpeech
    /// Nothing was written.
    case failed
}

@MainActor
@Observable
final class AppModel {
    private(set) var recorderState = RecordingState.idle
    private(set) var participants: [Participant] = []
    private(set) var glossary: [GlossaryTerm] = []
    /// How often each glossary term appears in the newest transcripts, keyed by the lowercased
    /// preferred spelling. The transcription prompt is much smaller than the glossary, so the
    /// Vocabulary tab shows these counts to explain which terms actually reach the model.
    private(set) var glossaryUsage: [String: Int] = [:]
    /// People already named on a call. The review window uses this to warn before the same
    /// person is given a second voice in the same call.
    private(set) var namedParticipants: [CallID: Set<ParticipantID>] = [:]

    /// Everyone recorded as being on each call, so a window that has to name a voice can offer the
    /// people who were actually there before the people who were not.
    private(set) var callParticipants: [CallID: [Participant]] = [:]
    private var sessionUnlockObserver: NSObjectProtocol?
    private var appTerminationObserver: NSObjectProtocol?
    private var appActivationObserver: NSObjectProtocol?
    private(set) var recentCalls: [RecentCallSummary] = []
    /// True once the first read of the database has finished, successfully or not.
    ///
    /// The menu bar can look empty for two different reasons: there is nothing to show, or the
    /// read has not finished. A render and a person both need to tell those apart.
    private(set) var metadataIsLoaded = false
    private(set) var copiedTranscriptCallID: CallID?
    private(set) var processingJobs: [ProcessingJob] = []
    /// The calls behind the unfinished jobs, so the Recovery rows can name them. A job carries
    /// only a call id, and four rows reading "Transcribing audio" identify nothing.
    private(set) var processingCallSummaries: [CallID: RecentCallSummary] = [:]
    /// The call whose running stage the app can end right now, if any.
    ///
    /// A transcription that stopped making progress used to be stoppable only from outside the
    /// app: the row showed the stage, and no surface held a control that ended the work. This is
    /// the call whose row carries Stop, and it is nil whenever no stoppable stage is running.
    private(set) var stoppableCallID: CallID?
    /// The call the user stopped, kept until they retry it or put the notice away.
    private(set) var stoppedProcessingCallID: CallID?
    /// The flag the running stage polls, written when the user stops it.
    @ObservationIgnored private var stageCancellation: ProcessCancellation?
    /// For a render: the row that draws the Stop control. Nil in the running app.
    var previewStoppableCallID: CallID?
    /// For a render: the stopped notice the preview draws. Nil in the running app.
    var previewStoppedProcessingCallID: CallID?
    /// For a render: the row drawn as a call that lost the other side of its conversation.
    var previewSystemAudioCallID: CallID?
    /// Calls whose unfinished job has nothing left to work with. Retrying one cannot succeed, so
    /// the Recovery pane offers to remove the row instead of a button that fails again.
    private(set) var unfinishableCallIDs: Set<CallID> = []

    /// The assertion that keeps this app out of App Nap, and the one kept while recording.
    private var applicationActivity: NSObjectProtocol?
    private var recordingActivity: NSObjectProtocol?

    private(set) var speakerReviews: [SpeakerReviewItem] = []
    /// Every voice of the calls the window shows, by cluster, whatever was decided about it.
    ///
    /// The list above is the voices still waiting, which is what the cards are made of. The picture
    /// draws every voice, so clicking one that was named on an earlier pass needs the stored review
    /// for it, not a card: without this the window could show a name and offer no way to change it.
    private(set) var speakerReviewsByCluster: [SpeakerClusterID: SpeakerReviewItem] = [:]
    /// How many voices each call's transcript holds, and how many of them carry a name.
    ///
    /// Read while the review window loads its evidence, from the transcript of each call that has a
    /// voice waiting. The list of reviews holds only the voices still waiting, so it cannot answer
    /// this question: see SpeakerVoiceCount.
    private(set) var speakerVoiceCounts: [CallID: SpeakerVoiceCount] = [:]
    private(set) var speakerReviewEvidence: [SpeakerClusterID: SpeakerReviewPlayback.Evidence] = [:]
    /// When each voice of a call spoke, for the timeline above the cards that name them.
    private(set) var speakerTimelines: [CallID: SpeakerTimeline] = [:]
    /// The screen photographs kept beside each call, in clock order.
    private(set) var speakerCallScreenshots: [CallID: [CallScreenshot]] = [:]
    /// Every call the review window can open, newest first.
    ///
    /// The list starts as the calls with a voice to name and grows to the recent calls that have a
    /// transcript. A finished call with every voice named still has a timeline and may have screen
    /// photographs, and it has to be reachable from the same window.
    private(set) var speakerReviewCallIDs: [CallID] = []
    /// A call the next opening of the review window should land on.
    ///
    /// The menu bar can open the window from a particular row, and a window that always started on
    /// the newest call would make the row pressed a suggestion rather than an instruction.
    var speakerReviewFocusCallID: CallID?
    /// The recording a call is played from while its voices are being named.
    private(set) var speakerCallAudioURLs: [CallID: URL] = [:]
    /// Why a call's timeline and samples could not be read, by call.
    ///
    /// The window showed a loading spinner whether the read was still running or had already
    /// failed, so a transcript the app could not decode looked like work in progress forever. A
    /// legacy call held a microphone segment whose participant identifier was written as plain
    /// text; the decoder refused the file, and both the timeline and every sample stayed on
    /// "Loading…". The failure is kept per call so the surface can name it and offer a retry.
    private(set) var speakerReviewLoadFailures: [CallID: String] = [:]
    private(set) var speakerReviewCallDates: [CallID: Date] = [:]
    private(set) var voiceProfileSummaries: [VoiceProfileSummary] = []
    private(set) var recoverableArtifacts: [RecoverableArtifact] = []
    private(set) var recoveryMessage: String? {
        didSet {
            // Writing the message is what stamps the clock, and it always resets the tone: a
            // sentence set here is the ordinary case, which is something having been done. The
            // failure paths go through announceProblem instead, so the tone can never disagree
            // with the text because the two were set in the wrong order.
            recoveryOutcome = .done
            stampRecoveryMessage()
        }
    }

    /// When the message above was written, or nil once it has been on screen long enough.
    ///
    /// The popover is where a recording is discarded and where a repair is started, and it used to
    /// say nothing when either worked: the state flipped, and the sentence explaining what had
    /// happened was only written into a Diagnostics footnote in Settings. Worse, the reassuring
    /// half of that sentence — that the recording is still recoverable for a day — was the half
    /// nobody saw.
    ///
    /// So the popover says it, and stops saying it on its own. This is a separate clock rather than
    /// a second copy of the text, because the two surfaces want different lifetimes: the popover
    /// reports what just happened, and Settings keeps the last result as a record. Clearing this
    /// one leaves the record alone.
    private(set) var recoveryMessageAt: Date?

    /// How the message above should read: something done, or something refused.
    private(set) var recoveryOutcome: RecoveryNotice.Outcome = .done

    /// What the last speaker repair did, kept so the Repair card can say it ran and what it found.
    ///
    /// The repair runs when the person asks for it from Settings, and it acted silently whether it
    /// changed anything or not. Someone looking at a call that still shows one person on several
    /// voices can press the button and read whether the check had run at all, or had run and
    /// decided those voices really are one person. Both are answers; only the second one means
    /// there is nothing left to fix.
    private(set) var lastSpeakerReconcile: SpeakerReconcileSummary?
    private(set) var voiceIdentityError: String?

    /// Whether the voice-profile key has been read, and what stopped it.
    ///
    /// The key lives in the login keychain, and reading it can wait on a permission dialog. A read
    /// that is still waiting and a read that has not been tried look the same from a bare optional,
    /// so a window that asked "is there an error" answered no and drew "Encrypted voice-profile
    /// storage is available" while the read was in fact parked on a dialog the user could not see.
    /// The state is explicit so the surface can say which of the three it is in.
    private(set) var voiceIdentityState: VoiceIdentityState = .checking

    /// Whether macOS has granted Screen Recording, which is what system audio needs.
    ///
    /// Checked at launch with `CGPreflightScreenCaptureAccess`, which reports the state without
    /// raising a dialog. Without the grant the capture does not fall back to the microphone: it
    /// throws, and the error that reached the surface named no permission and no way to grant one.
    /// The state is kept here so the popover can say what is wrong before a call is attempted,
    /// rather than after one has failed.
    private(set) var screenRecordingGranted = AppModel.initialScreenRecordingGranted

    /// Whether the Screen Recording record was cleared so the grant could be asked for again.
    ///
    /// macOS keeps the grant for the exact copy of the app that asked, and this app replaces
    /// itself when it updates, so a switch can be on in System Settings while the copy that runs
    /// is refused. Clearing that record is the repair, and the card has to say what is left to do
    /// afterwards: turn on the switch, which is this copy's now, and restart.
    private(set) var screenRecordingAskedAgain = false

    /// Whether macOS has granted the microphone, which is what the person's own side needs.
    ///
    /// Without it a recording does not fail: it starts, the other side arrives, and the
    /// microphone track is empty. Every recording in the library on 2026-10-08 was in that state
    /// and nothing had said so, which is why the state is kept here and drawn on the surface the
    /// person opens most.
    private(set) var microphoneGranted = AppModel.initialMicrophoneGranted

    /// Lets a render show the surface with the microphone granted, which is the ordinary Mac.
    static var initialMicrophoneGranted: Bool {
        guard !isPreviewMode else { return true }
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Lets a render show the card a missing Screen Recording grant draws.
    ///
    ///     CALL_RECORDER_SCREEN_PERMISSION=denied scripts/preview.sh
    ///
    /// The grant is a system fact, and a render of the popover on a Mac that has it can never show
    /// what a person without it sees. The flag exists so the sentence and the button can be looked
    /// at, which is the only way to check that a failure this common says the right thing.
    static var initialScreenRecordingGranted: Bool {
        guard isPreviewMode else { return CGPreflightScreenCaptureAccess() }
        guard let raw = ProcessInfo.processInfo.environment["CALL_RECORDER_SCREEN_PERMISSION"]
        else { return true }
        return raw.lowercased() != "denied"
    }

    /// Records the key state outside the app whenever it changes.
    ///
    /// The state is the answer to "is the speaker feature usable, and if not why", and it is the
    /// one question that cannot be answered by looking at the window: a keychain read that is
    /// parked on a dialog draws a normal-looking window. Writing the state where it can be read
    /// while the app is closed turns that into a fact anyone can check.
    private static func recordVoiceIdentityState(_ state: VoiceIdentityState) {
        // A render reads the real preferences but is not the real app, and this key is meant to say
        // what the installed app found when it started. Letting a render write it would replace
        // that with the render's own answer.
        guard !isPreviewMode else { return }
        let word = switch state {
        case .checking: "checking"
        case .waitingForPermission: "waiting-for-keychain-permission"
        case .available: "available"
        case .unavailable: "unavailable"
        }
        preferences().set(
            ISO8601DateFormatter().string(from: Date.now) + " " + word,
            forKey: "last-voice-identity-state"
        )
    }
    private(set) var speakerRuntimeMessage = "Speaker setup has not been checked."
    private(set) var checkingSpeakerRuntime = false
    /// Whether the last speaker check found the models missing from the local cache.
    ///
    /// The chip says "needs setup" for every reason a check can fail, and only one of them is
    /// something the app can do by itself: the models are data the app can fetch. This is what
    /// decides whether the review window offers that download.
    private(set) var speakerModelsNeedDownloading = false
    /// Whether a fetch of those models is running.
    private(set) var downloadingSpeakerModels = false
    private(set) var speakerAnalysisIssues: [SpeakerAnalysisIssue] = []
    private(set) var reviewingSpeakerIDs: Set<SpeakerClusterID> = []
    /// The excerpts whose assignment is being written, so the control can say so.
    private(set) var movingLineRanges: Set<String> = []
    private(set) var speakerReviewFailure: String?
    var selectedParticipantIDs: Set<ParticipantID> = []
    /// The finished call whose participants the Participants window is editing, if any.
    private(set) var participantEditingCallID: CallID?
    /// When the current recording started, so the menu bar can show how long it has been running.
    private(set) var recordingStartedAt: Date?
    /// How much of this call was recorded before the current run of the recorder.
    ///
    /// The popover's timer used to count from the moment recording started and never stopped, so a
    /// call paused for ten minutes read ten minutes longer than it was. Nothing captures audio while
    /// paused, so the number was not the length of the recording: it was the length of the sitting.
    /// Every previous run of this call is added up here and the live run is measured from the start
    /// of the current one.
    private(set) var recordedSecondsBeforePause: TimeInterval = 0
    /// When the pause began, so the popover's clock has a time to anchor its tick to while the
    /// recorder is stopped. The number it draws does not change; a still clock still needs a pulse.
    private(set) var recordingPausedAt: Date?
    /// Whether screenshots are on for the call that is running now.
    ///
    /// This is deliberately separate from the saved preference. By default, a recording starts
    /// with screenshots off, so a switch left on for yesterday's call cannot begin photographing
    /// the screen by itself today. The menu bar switch turns this on for the current call; the
    /// Settings choice only decides the starting state.
    private(set) var screenshotsActiveForCurrentCall = false
    var settings: AppSettings {
        didSet {
            // A dismissed reminder belongs to the state it was dismissed in. Switching automatic
            // recording back on and off again is a new decision about it, so the reminder is due
            // again; without this the card could never return, and the one place that explains the
            // setting would stay silent for good.
            if settings.automaticDetectionEnabled, !oldValue.automaticDetectionEnabled {
                settings.automaticDetectionNoticeDismissed = false
            }
            // The wait between checks is running on the step that was in force when it started.
            // A change to the setting ends that wait, so the choice takes effect now rather than
            // after the day it may have replaced.
            if settings.appUpdateCheckInterval != oldValue.appUpdateCheckInterval {
                appUpdater.setCheckInterval(settings.appUpdateCheckInterval.seconds)
            }
            // A choice made in Settings while a call runs applies to that call. The interval and
            // the size take effect at the current place on the clock; the switch decides whether
            // this call should be taking pictures at all.
            if settings.screenshotsEnabled != oldValue.screenshotsEnabled,
                recorderState.phase == .recording || recorderState.phase == .paused
            {
                screenshotsActiveForCurrentCall = settings.screenshotsEnabled
            }
            if settings.screenshotsEnabled != oldValue.screenshotsEnabled
                || settings.screenshotInterval != oldValue.screenshotInterval
                || settings.screenshotResolution != oldValue.screenshotResolution {
                syncScreenshotCapture()
            }
            saveSettings()
        }
    }
    var startAtLoginEnabled: Bool {
        didSet { updateStartAtLogin() }
    }
    var errorMessage: String?
    private(set) var errorDetails: String?

    /// The models the app needs but does not ask anyone to choose between.
    let supportingManager: SupportingModelManager
    /// The Python environment the transcription model runs in.
    let speechRuntime: SpeechRuntime
    /// The reader that runs the model on a recording.
    let qwenEngine: QwenEngine
    /// The bearer token for the remote reader, held only while the app runs.
    ///
    /// The Keychain is the store; this is the copy the settings field edits. It is read when the
    /// pane opens or when a remote reading needs it, so a launch that never uses the remote reader
    /// never asks the Keychain for an item.
    var speechEndpointToken = ""
    private(set) var speechEndpointTokenLoaded = false
    private(set) var speechEndpointTokenError: String?
    /// The last connection check, shown in the Speech reader card.
    var speechEndpointTest = SpeechEndpointTestState.idle
    private let applicationDirectory: URL
    private let store: CallStore?
    private var speakerStore: SpeakerStore?

    private var diarizer: Diarizer? {
        guard let script = Self.diarizerScriptURL() else { return nil }
        let managedPython = applicationDirectory.appending(path: "python/bin/python3")
        let configuredPython = (defaults.string(forKey: "speaker-python")
            ?? ProcessInfo.processInfo.environment["CALL_RECORDER_PYTHON"])
            .map { URL(filePath: $0) }
        let python = configuredPython ?? managedPython
        guard FileManager.default.isExecutableFile(atPath: python.path) else { return nil }
        return Diarizer(
            python: python,
            script: script,
            ffmpeg: ToolLocator.standard.locate("ffmpeg")
        )
    }

    /// The speaker-detection script.
    ///
    /// The installed app copies it into Contents/Resources, where the main bundle finds it. A
    /// bare build keeps it in a resource bundle beside the executable, which the main bundle does
    /// not look in: the preview renderer found nothing, so every render reported "Speaker
    /// detection needs setup" for a runtime that was working. The lookup is written out rather
    /// than using the generated accessor, which would stop the process instead of returning nil.
    private static func diarizerScriptURL() -> URL? {
        scriptURL(named: "diarize")
    }

    /// The transcription script, found the same two ways as the speaker script.
    private static func transcriptionScriptURL() -> URL? {
        scriptURL(named: "qwen_asr")
    }

    /// Finds a Python script that travels inside the app.
    ///
    /// The installed app copies it into Contents/Resources, where the main bundle finds it. A bare
    /// build keeps it in a resource bundle instead, which the main bundle does not look in: the
    /// preview renderer found nothing, so every render reported a missing script for a runtime that
    /// was working, and a test run found nothing either. Three places are looked in, because the
    /// three layouts put the bundle in different rooms: the main bundle's own resources, the folder
    /// beside the executable, and the Resources folder a test bundle keeps beside its executable.
    /// The lookup is written out rather than using the generated accessor, which would stop the
    /// process instead of returning nil.
    nonisolated static func scriptURL(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "py") { return url }
        var directories: [URL] = []
        if let resources = Bundle.main.resourceURL {
            directories.append(resources)
        }
        // Symlinks are resolved: SwiftPM points .build/debug at the real build directory, and
        // listing through the link fails.
        if let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let beside = executable.deletingLastPathComponent()
            directories.append(beside)
            directories.append(
                beside.deletingLastPathComponent().appending(path: "Resources", directoryHint: .isDirectory)
            )
        }
        for directory in directories {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: nil
            )) ?? []
            for entry in entries where entry.pathExtension == "bundle" {
                if let bundle = Bundle(url: entry),
                   let url = bundle.url(forResource: name, withExtension: "py") {
                    return url
                }
            }
        }
        return nil
    }

    /// What a transcript says it was read with.
    static let transcriptionModelName = QwenEngine.readerName

    private let pipeline: CallPipeline?
    private let indexer: IndexerClient?
    /// The JavaScript runtime the indexer runs on, fetched rather than carried in the bundle.
    let indexerRuntime: IndexerRuntimeInstaller
    /// Follows the releases of this app's repository and installs a newer one when the app quits.
    let appUpdater: AppUpdateChecker
    @ObservationIgnored private lazy var processor: MeetingProcessor? = {
        guard let store else { return nil }
        return MeetingProcessor(store: store, runStage: { [weak self] job in
            guard let self else { throw BackgroundProcessingError.appUnavailable }
            return try await self.runProcessingStage(job)
        }, onChange: { [weak self] in
            await self?.refreshMetadataFromProcessor()
        }, onStageCancelled: { [weak self] callID in
            await self?.processingStageWasCancelled(callID)
        })
    }()
    private let activityMonitor = AudioActivityMonitor()
    /// The microphones macOS offers, kept current while the app runs.
    ///
    /// The Settings row that offers a choice reads this rather than asking the audio system at the
    /// moment it draws, so plugging a headset in while the window is open is answered by the menu
    /// itself instead of after a restart.
    let audioDevices = AudioDeviceWatcher()
    /// Keeps the menu bar icon blinking while a recording runs.
    ///
    /// Owned here rather than by the label: a menu bar label's own timers do not start until the
    /// menu is first drawn, and the icon's job is to say "a call is being captured" while the
    /// popover is closed.
    let menuBarBlinker = MenuBarBlinker()
    /// The half of the blink the menu bar label draws.
    ///
    /// The blinker reports every half, and this is where it lands: a change of a nested object is
    /// not a change of this one, and the label listens to this one. It is what made the difference
    /// on 2026-10-13 — the blink ran behind a label that never redrew.
    ///
    /// The label draws the glyph at this half's ink: full strength is one, and the two halves of
    /// the pulse are the two grays in `MenuBarView.statusItemOpacity`.
    private(set) var menuBarIconDimmed = false
    /// A bounded listen to the chosen microphone, for the level row in Settings.
    ///
    /// The row draws the capture's own microphone track while a recording runs. With nothing being
    /// recorded there is no capture to read, and this is what answers "does it hear me" before the
    /// call, through the same capture. It is stopped the moment a recording starts, because holding
    /// the microphone while the recorder wants it is nobody's idea of a check.
    let microphoneCheck: MicrophoneCheck
    /// True when the app was started only to look at its windows.
    ///
    /// Reviewing a layout change should not require packaging, signing, and installing the app,
    /// and it must not start a recording. In preview mode the model reads the real database and
    /// renders the real windows, but nothing watches the microphone, nothing is processed, and
    /// nothing is written.
    static let isPreviewMode = ProcessInfo.processInfo.environment["CALL_RECORDER_PREVIEW"] == "1"

    /// Renders the popover as a new install sees it: no calls, no voices, no glossary usage.
    ///
    /// The first screen of a new install is the one surface that could not be reviewed at all.
    /// Every render reads the real library, so the empty state was reachable only by deleting that
    /// library. It matters more than the others for two reasons: it is the first thing a person
    /// sees after installing, and it is the only state in which the popover has nothing to say
    /// about a call. The flag hides the library from the render and changes nothing else.
    static let isEmptyLibraryPreview =
        isPreviewMode && ProcessInfo.processInfo.environment["CALL_RECORDER_EMPTY_LIBRARY"] == "1"

    /// The recent row drawn in its hovered state, for a render.
    ///
    /// A hover comes from a pointer, and an off-screen render has none, so the row's highlight had
    /// never been in a picture and its insets had never been looked at. Only the renderer sets
    /// this, and only in preview mode.
    var previewHoveredCallID: CallID?

    /// Set by the renderer once it has put a review card in place, so the window's own refresh
    /// does not clear it. Only the renderer sets this.
    private(set) var previewSeededReviewCard = false

    /// The voice the picture is drawn with its selection on, for a render.
    ///
    /// A click comes from a pointer and an off-screen render has none, so the three things a click
    /// does had never been in a picture: the stroke on the row that was clicked, the stroke on the
    /// card it opens, and that card moving to the top of the list. The renderer names the voice, and
    /// the window starts with it selected. Only the renderer sets this, and only in preview mode.
    var previewSelectedSpeakerClusterID: SpeakerClusterID?
    private let captureSession: AudioCaptureSession
    private let screenshotCapture = ScreenshotCaptureSession()
    private var captureOperationInFlight = false
    /// Set while a pause or a stop is closing the audio and its photographs. The phase can still
    /// read `.recording` during that wait, so a settings change or a permission refresh arriving
    /// then must not start the timer the transaction has just cancelled.
    private var screenshotCaptureTransitioning = false
    private var activeSessionDirectory: URL?
    private var capturedSegments: [CaptureSegment] = []
    private var nextSegmentIndex = 1
    private var activeCallID: CallID?
    private var finalizedAudioURL: URL?
    private let backgroundFinalization: BackgroundAudioFinalization
    private(set) var backgroundState = BackgroundFinalizationState()
    private var backgroundCompletedCallIDs: Set<CallID> = []
    private var backgroundDiagnosedFailures: Set<CallID> = []
    /// The number of voices a person asked for, for one call, until the app quits.
    ///
    /// Kept beside the call rather than in the settings because it is a judgement about one
    /// recording: this call held four voices, whatever the list of people on it said.
    private var speakerCountOverrides: [CallID: Int] = [:]
    private var launchStartConsumed = false
    private var stopGraceTask: Task<Void, Never>?
    /// Bumped when a grace is cancelled or replaced, so queued work can identify itself.
    private var stopGraceGeneration = 0
    /// The wait between a busy microphone and a recording that starts by itself.
    private var automaticStartTask: Task<Void, Never>?
    private var recordingLimitTask: Task<Void, Never>?
    private var modelMaintenanceTask: Task<Void, Never>?
    private var speakerReviewRequestTask: Task<Void, Never>?
    private var captureQueue = CaptureCommandQueue()
    private static let settingsKey = "app-settings"
    private static let startAtLoginKey = "start-at-login"

    /// Where saved preferences are read and written.
    ///
    /// The app uses the standard domain. A build started from the command line has no bundle
    /// identifier, so `UserDefaults.standard` there is a different, empty domain: a layout render
    /// then drew every settings-dependent pane with default values, and the Models pane claimed
    /// the selected model was not downloaded while the installed one was. A render that shows the
    /// wrong settings cannot be used to review the pane, and reporting a fault from it would be
    /// reporting a fault that does not exist.
    private static func preferences() -> UserDefaults {
        guard isPreviewMode else { return .standard }
        // A sandboxed render must not read or write the real preferences either, or taking a
        // picture would change the settings the installed app uses.
        if previewHomeDirectory() != nil,
           let suite = UserDefaults(suiteName: previewDefaultsIdentifier)
        {
            return suite
        }
        guard let suite = UserDefaults(suiteName: productionIdentifier) else { return .standard }
        return suite
    }

    /// The UserDefaults domain a sandboxed preview home reads and writes.
    private static let previewDefaultsIdentifier = "local.callrecorder.app.preview"

    /// An isolated home directory for a layout render, when the environment names one.
    ///
    /// A render normally reads the real library, which is what makes the picture worth taking.
    /// A picture published in the repository must not carry somebody's call history or their
    /// colleagues' names, so `CALL_RECORDER_PREVIEW_HOME` points the model at a throwaway
    /// directory instead. It is honored only in preview mode, so a normal launch cannot be
    /// redirected by the variable.
    private static func previewHomeDirectory() -> URL? {
        guard isPreviewMode,
              let path = ProcessInfo.processInfo.environment["CALL_RECORDER_PREVIEW_HOME"],
              !path.isEmpty
        else { return nil }
        return URL(filePath: path, directoryHint: .isDirectory)
    }

    /// The identifier the installed app writes under, so a render can find it without a bundle.
    private static let productionIdentifier = "local.callrecorder.app"
    private let defaults = preferences()

    private var artifactRecovery: ArtifactRecovery {
        ArtifactRecovery(
            directory: applicationDirectory.appending(
                path: "Recently Deleted",
                directoryHint: .isDirectory
            ),
            recordingsRoot: URL(filePath: settings.outputDirectory, directoryHint: .isDirectory),
            retention: 24 * 60 * 60
        )
    }

    private var transcriptRevisionManager: TranscriptRevisionManager {
        TranscriptRevisionManager(
            root: applicationDirectory.appending(
                path: "Transcript Revisions",
                directoryHint: .isDirectory
            )
        )
    }

    init() {
        let capture = AudioCaptureSession()
        captureSession = capture
        microphoneCheck = MicrophoneCheck(session: capture)
        let applicationDirectory = Self.previewHomeDirectory()
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Library/Application Support/CallRecorder", directoryHint: .isDirectory)
        self.applicationDirectory = applicationDirectory
        // The components beside them keep another: a model that is one file and a model that is
        // five are not the same shape, and a shared record would have to describe both.
        supportingManager = SupportingModelManager(applicationDirectory: applicationDirectory)
        let python = SpeechRuntimeRequirement.python(applicationDirectory: applicationDirectory)
        speechRuntime = SpeechRuntime(
            python: python,
            managedPython: SpeechRuntimeRequirement.managed(applicationDirectory: applicationDirectory)
        )
        // The reader is made once and kept: the model takes seconds to load into the graphics
        // memory, and the call read at noon should not load it again after the call read at nine.
        qwenEngine = QwenEngine(
            python: python,
            script: Self.transcriptionScriptURL(),
            ffmpeg: ToolLocator.standard.locate("ffmpeg"),
            model: SupportingModel.qwenModel(
                in: applicationDirectory,
                revision: supportingManager.record(forID: SupportingModel.qwen3ASRID)?.revision
            )
        )
        // Watch every window, so windows opened from menus or the Window menu also come forward.
        WindowPresentation.startObservingWindows()
        if
            let data = defaults.data(forKey: Self.settingsKey),
            let stored = try? JSONDecoder().decode(AppSettings.self, from: data)
        {
            settings = stored
        } else {
            settings = .default
        }
        startAtLoginEnabled = defaults.object(
            forKey: Self.startAtLoginKey
        ) as? Bool ?? true
        errorDetails = defaults.string(forKey: "last-error")
        let localStore = try? CallStore(path: applicationDirectory.appending(path: "calls.db").path)
        let tools = ToolLocator.standard
        store = localStore
        if
            let localStore,
            let ffmpeg = tools.locate("ffmpeg"),
            let ffprobe = tools.locate("ffprobe")
        {
            pipeline = CallPipeline(
                store: localStore,
                finalizer: MediaFinalizer(ffmpeg: ffmpeg, ffprobe: ffprobe)
            )
        } else {
            pipeline = nil
        }
        indexer = IndexerClient.standard(applicationDirectory: applicationDirectory)
        indexerRuntime = IndexerRuntimeInstaller(
            applicationDirectory: applicationDirectory,
            unpacker: Bundle.main.url(forResource: "bun", withExtension: nil, subdirectory: "indexer"),
            remoteURL: IndexerClient.runtimeArchiveURL(),
            expectedHash: IndexerClient.runtimeArchiveHash()
        )
        appUpdater = AppUpdateChecker(
            applicationDirectory: applicationDirectory,
            defaults: defaults,
            requestTermination: { NSApplication.shared.terminate(nil) }
        )
        let backgroundFinalization = BackgroundAudioFinalization(
            store: localStore,
            pipeline: pipeline
        )
        self.backgroundFinalization = backgroundFinalization
        Task {
            await backgroundFinalization.setOnChange { [weak self] state in
                Task { @MainActor [weak self] in
                    self?.handleBackgroundStateChange(state)
                }
            }
        }
        updateStartAtLogin()
        startApplicationActivity()
        // Nothing of ours is running this early, so a model server still holding one of this app's
        // model files is a leftover from a build that crashed or that leaked, and it goes before
        // anything else happens.
        let modelsDirectory = applicationDirectory.appending(
            path: "models",
            directoryHint: .isDirectory
        )
        Task.detached(priority: .utility) {
            OrphanedModelServers.endLeftovers(modelsDirectory: modelsDirectory)
        }
        // Read through the setting every time, so turning automatic updates off takes effect at
        // the next check rather than at the next launch.
        appUpdater.automaticUpdatesEnabled = { [weak self] in
            self?.settings.automaticAppUpdatesEnabled ?? true
        }
        // The step the user chose is handed over once, here; every later change arrives through
        // the settings observer above.
        appUpdater.setCheckInterval(settings.appUpdateCheckInterval.seconds)
        Task {
            await loadMetadata()
            // Preview mode stops here. Everything below either watches the microphone, writes
            // to the database, or talks to the network, and a layout review needs none of it.
            if Self.isPreviewMode { return }
            await processor?.start()
            startSpeakerReviewRequestPolling()
            observeSessionUnlock()
            observeApplicationActivation()
            // Two repairs run here, and this is the order they have to run in.
            //
            // Cleanup removes a call's working folder once its transcript is promoted. Where the
            // row was not repointed at the promoted file first, it went on naming the removed
            // folder and Open on that row did nothing. The file is written back from the saved
            // text, which is also what gives the second repair a file to read: a merge or an edit
            // made outside the app can leave a transcript naming someone who is no longer a
            // separate person, and that line cannot be corrected in a file that is not there.
            await restoreMissingTranscriptFilesNow(announceWhenClean: false)
            await refreshStaleTranscriptHeadersNow(announceWhenClean: false)
            // Fourth, and last of the housekeeping, because it is the only one that removes rather
            // than writes. It runs after the restore above so a call whose file was just written
            // back is judged once, and it does nothing at all when every file holds speech, which
            // is the ordinary case: the test reads the text the row already carries.
            _ = await removeTranscriptsWithNoSpeech()
            // Last of the three, and after both, because a transcript with no file on disk cannot
            // show a correction and a header written before a name changed is a separate fault.
            // This one rewrites files that already exist, so it runs only when the glossary it
            // was written under has changed since the library was last repaired.
            await reapplyTranscriptRulesIfNeeded()
            // Fifth: close the queue rows that no longer owe anything.
            //
            // It runs after the repairs above, because those are what leave a row behind when they
            // index a call themselves, and it must run after the pipeline started so it cannot
            // close a job the processor is working on.
            await settleCompletedIndexingJobsNow()
            activityMonitor.start(
                ignoringNonCallApps: { [weak self] in
                    self?.settings.ignoresNonCallApps ?? true
                },
                onChange: { [weak self] isActive in
                    self?.microphoneActivityChanged(isActive)
                },
                onCallChange: { [weak self] isActive in
                    self?.callActivityChanged(isActive)
                }
            )
            // These used to run from the menu bar label's onAppear, which macOS does not
            // call until the menu is first drawn. Automatic model updates waited for a click
            // that might never come, so they start here instead.
            startFromLaunchArgumentIfNeeded()
            startModelMaintenance()
            prepareSupportingModels()
            observeApplicationTermination()
            appUpdater.start()
            // The clips the speaker review plays are a cache: the recording is the record, and
            // anything nobody has listened to for a fortnight can go.
            speakerSamples?.prune()
            Logger(subsystem: "local.callrecorder.app", category: "models")
                .notice("launch setup reached the model maintenance step")
        }
    }

    /// Gets what the next recording needs out of the way while the app is idle.
    ///
    /// The transcript indexer's runtime is 36 MB and arrives as a download, so it is fetched at
    /// launch rather than while a call waits to be indexed. The transcription model is not fetched
    /// here: it is two and a half gigabytes, and that is a download somebody has to agree to. The
    /// row on the Models pane is where they do.
    private func prepareSupportingModels() {
        indexerRuntime.install()
        speechRuntime.refresh()
    }

    var menuBarSymbol: String {
        switch recorderState.phase {
        case .idle: "waveform"
        case .recording: "record.circle.fill"
        case .paused: "pause.circle.fill"
        case .finalizing: "waveform.badge.checkmark"
        case .awaitingParticipants: "person.2"
        case .transcribing: "text.bubble"
        case .indexing: "magnifyingglass"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    var statusLabel: String {
        switch recorderState.phase {
        case .idle: "Ready"
        case .recording: "Recording"
        case .paused: "Paused"
        case .finalizing: "Saving Audio"
        case .awaitingParticipants: "Add Participants"
        case .transcribing: "Transcribing"
        case .indexing: "Indexing"
        // A short state word, not the sentence. The popover draws this on the status line and
        // then repeats the reason in the card under it, so returning the message here printed
        // the same sentence twice in the space a user reads first.
        case .failed: "Needs attention"
        }
    }

    /// What the current stage is doing, for the line under the header while a call is processed.
    ///
    /// The stage comes from the job itself, so the popover says "Detecting speakers" rather than
    /// the phase name it already shows in the header. When the job is not readable the phase's
    /// own wording is the honest fallback.
    var processingDetail: String {
        guard let activeCallID,
              let stage = processingJobs.first(where: { $0.callID == activeCallID })?.stage
        else {
            switch recorderState.phase {
            case .finalizing: return "Writing the audio file"
            case .transcribing: return ProcessingStage.transcribing.displayDetail
            case .indexing: return ProcessingStage.indexing.displayDetail
            default: return "Working"
            }
        }
        return stage.displayDetail
    }

    var availableMicrophones: [AudioInputDevice] {
        audioDevices.microphones
    }

    /// What the microphone track of a running recording is delivering right now, in decibels.
    ///
    /// Nil while nothing is captured, which is what the Settings level row draws as an empty bar:
    /// a reading from before the pause says nothing about now.
    func currentMicrophoneDecibels() -> Double? {
        captureSession.microphoneLevels.currentDecibels()
    }

    /// What the system track of a running recording is delivering, for the popover's monitor.
    ///
    /// Separate from the microphone on purpose: the shared meter answers "has the call gone
    /// quiet", and this one answers "is the other side arriving at all".
    func currentSystemDecibels() -> Double? {
        captureSession.systemLevels.currentDecibels()
    }

    /// Whether the running capture has stopped writing one of its tracks, and why.
    ///
    /// The monitor draws this instead of a level when it is set: a track that failed keeps its
    /// buffers arriving, so the bars would otherwise go on moving over audio that never reaches
    /// the file. Nil while both tracks are writing, and while nothing is being recorded.
    var audioMonitorTrackFailure: String? {
        guard recorderState.phase == .recording else { return nil }
        return captureSession.capturingTrackFailure
    }

    /// Both tracks of whatever is listening now, or an idle reading when nothing is.
    ///
    /// A check and a recording are the two ways this app listens, and the monitor draws whichever
    /// one is running with the same bar. A paused recording is not listening: its capture is
    /// closed, and a bar holding its last reading would say the microphone is open when it is not.
    var audioMonitorReading: AudioMonitor.Reading {
        // The phase says a call is being recorded; the capture says audio is arriving. They differ
        // in the moment between the two and in a layout render, and a monitor that read the phase
        // alone called both of those a dead microphone.
        if recorderState.phase == .recording, captureSession.isCapturing {
            return AudioMonitor.Reading(
                listening: true,
                // Each resume opens a fresh stream and resets both meters.
                seconds: max(0, recordingStartedAt.map { -$0.timeIntervalSinceNow } ?? 0),
                microphoneDecibels: currentMicrophoneDecibels(),
                microphoneHasSignal: captureSession.microphoneLevels.hasHeardSound,
                systemDecibels: currentSystemDecibels(),
                systemHasSignal: captureSession.systemLevels.hasHeardSound
            )
        }
        if microphoneCheck.isRunning {
            return AudioMonitor.Reading(
                listening: true,
                seconds: microphoneCheck.secondsListening ?? 0,
                microphoneDecibels: microphoneCheck.currentDecibels(),
                microphoneHasSignal: microphoneCheck.microphoneHasSignal,
                systemDecibels: microphoneCheck.currentSystemDecibels(),
                systemHasSignal: microphoneCheck.systemHasSignal
            )
        }
        return .idle
    }

    /// Starts or stops the Settings level check on the microphone the next recording would use.
    ///
    /// "Follow the system" is answered by naming no device, because that is the same instruction
    /// the recorder takes: the audio system's own choice decides.
    /// Starts or stops the Settings level check on the microphone the next recording would use.
    ///
    /// "Follow the system" is answered by naming no device, because that is the same instruction
    /// the recorder takes: the audio system's own choice decides.
    func toggleMicrophoneCheck() async {
        guard !microphoneCheck.isRunning else {
            await microphoneCheck.stop()
            return
        }
        // A check only starts while the recorder is doing nothing: a recording owns the microphone,
        // and a capture that is changing hands is about to.
        guard canStartMicrophoneCheck else { return }
        let chosen = selectedMicrophoneID
        await microphoneCheck.start(
            deviceID: chosen == AudioCaptureSession.systemMicrophoneID ? nil : chosen
        )
    }

    /// Whether a level check may start now: the recorder is idle and no capture is changing hands.
    var canStartMicrophoneCheck: Bool {
        recorderState.phase == .idle && !captureOperationInFlight
    }

    /// Whether a permission reset or a restart would interrupt capture.
    ///
    /// A reset clears a record a running capture depends on, and a restart ends the capture. A
    /// capture changing hands and a level check listening, starting or being put down hold the same
    /// devices, so they count too.
    var isCaptureBusy: Bool {
        Self.captureIsBusy(
            phase: recorderState.phase,
            captureInFlight: captureOperationInFlight,
            checkBusy: microphoneCheck.isBusy
        )
    }

    /// The rule behind isCaptureBusy, pulled out so the surfaces share it and a test can hold the
    /// truth table without building the model.
    nonisolated static func captureIsBusy(
        phase: RecordingPhase,
        captureInFlight: Bool,
        checkBusy: Bool
    ) -> Bool {
        phase == .recording || phase == .paused || captureInFlight || checkBusy
    }

    /// What a permission change says while a capture or a check is using the audio.
    private static let captureBusyMessage =
        "A recording or a microphone check is using the audio. Stop it first, then try again."

    /// The microphone choices the settings menu offers.
    ///
    /// The system's own choice comes first and is named for the device it points at today, so a
    /// person can see what following the system means before choosing it.
    var microphoneChoices: [AudioInputDevice] {
        AudioCaptureSession.microphoneChoices(
            systemDefaultID: audioDevices.systemDefaultID,
            devices: availableMicrophones
        )
    }

    var selectedMicrophoneID: String {
        get {
            // The saved choice is reported as it was saved. Resolving it here would collapse
            // "follow the system" into whichever device the system points at while the menu is
            // drawn, and the menu would then show that device as chosen instead of the choice.
            if settings.selectedMicrophoneID == nil
                || settings.selectedMicrophoneID == AudioCaptureSession.systemMicrophoneID {
                return AudioCaptureSession.systemMicrophoneID
            }
            guard let selected = settings.selectedMicrophoneID,
                availableMicrophones.contains(where: { $0.id == selected })
            else { return AudioCaptureSession.systemMicrophoneID }
            return selected
        }
        set { settings.selectedMicrophoneID = newValue.isEmpty ? nil : newValue }
    }

    var canRetryPendingCall: Bool {
        recorderState.phase == .failed && activeCallID != nil && finalizedAudioURL != nil
    }

    var backgroundSavingCount: Int {
        backgroundState.pendingCalls.count
    }

    /// The reason the screen photographs are not being written, while they are switched on.
    var screenshotFailure: String? {
        guard screenshotsActiveForCurrentCall else { return nil }
        return screenshotCapture.lastFailure
    }

    /// The menu-bar switch: screenshots for this call, not for every call from now on.
    var screenshotsCaptureEnabled: Bool {
        get {
            switch recorderState.phase {
            case .recording, .paused: screenshotsActiveForCurrentCall
            default: settings.screenshotsEnabled
            }
        }
        set {
            switch recorderState.phase {
            case .recording, .paused:
                screenshotsActiveForCurrentCall = newValue
                syncScreenshotCapture()
            default:
                settings.screenshotsEnabled = newValue
            }
        }
    }

    /// A call has to be running before the quick switch can turn screenshots on.
    var canToggleScreenshotsForCall: Bool {
        let inCall = recorderState.phase == .recording || recorderState.phase == .paused
        return inCall && (screenshotsActiveForCurrentCall || screenRecordingGranted)
    }

    var backgroundFailures: [BackgroundFinalizationFailure] {
        backgroundState.failures
    }

    func start() {
        Task { await beginRecording(automatic: false) }
    }

    func startFromLaunchArgumentIfNeeded() {
        guard
            !launchStartConsumed,
            ProcessInfo.processInfo.arguments.contains("--start-recording")
        else { return }
        launchStartConsumed = true
        start()
    }

    func pause() {
        captureQueue.enqueue { [weak self] in await self?.pauseRecording() }
    }

    func resume() {
        captureQueue.enqueue { [weak self] in await self?.resumeRecording() }
    }

    func stop() {
        captureQueue.enqueue { [weak self] in await self?.stopRecording(.person) }
    }

    /// Saves the participants shown in the Participants window and says what happened.
    /// A finished call is updated in place; a call that is still waiting for participants is
    /// queued for processing. A save with nowhere to go returns a message instead of doing
    /// nothing, because a button that silently does nothing reads as broken.
    @discardableResult
    func saveParticipants() async -> String? {
        if let callID = participantEditingCallID {
            return await saveParticipants(for: callID)
        }
        guard recorderState.phase == .awaitingParticipants else {
            return "This recording is no longer waiting for participants."
                + " Pick the call under Recent, then edit its participants."
        }
        errorMessage = nil
        await queueCurrentCall()
        return errorMessage
    }

    func saveParticipantSelection() {
        Task { _ = await saveParticipants() }
    }

    /// Remembers which call the Participants window edits, so saving reaches that call.
    func editParticipants(for call: RecentCallSummary) {
        participantEditingCallID = call.id
        Task {
            guard let store else { return }
            let existing = (try? await store.participants(for: call.id)) ?? []
            selectedParticipantIDs = Set(existing.map(\.id))
        }
    }

    /// Clears the edited call so a later save cannot write to the wrong call.
    func finishEditingParticipants() {
        participantEditingCallID = nil
    }

    func saveParticipantSelection(for callID: CallID) {
        Task { _ = await saveParticipants(for: callID) }
    }

    /// Updates one finished call: participants, transcript header, and the participant list.
    @discardableResult
    func saveParticipants(for callID: CallID) async -> String? {
        guard let store else { return "The local database could not be opened." }
        var priorParticipantIDs: [ParticipantID]?
        var revision: TranscriptRevision?
        do {
            priorParticipantIDs = try await store.participants(for: callID).map(\.id)
            try await store.setParticipants(Array(selectedParticipantIDs), for: callID)
            revision = try await refreshTranscriptParticipants(
                callID: callID,
                store: store,
                revisionManager: transcriptRevisionManager
            )
            try await refreshMetadata(from: store)
            return nil
        } catch {
            if let revision { try? transcriptRevisionManager.restore(revision) }
            if let priorParticipantIDs {
                try? await store.setParticipants(priorParticipantIDs, for: callID)
            }
            report(error, context: "Save Call Participants")
            return errorMessage ?? "The participants could not be saved."
        }
    }

    func retryPendingCall() {
        guard recorderState.phase == .failed, let activeCallID else { return }
        captureQueue.enqueue { [weak self] in
            guard let self else { return }
            apply(.recover)
            apply(.restorePendingSession(sessionID: SessionID(rawValue: activeCallID.rawValue)))
            await queueCurrentCall()
        }
    }

    /// Leaves the failed recording and returns the app to idle.
    ///
    /// The popover offers a retry only when the audio survived. Every other failure — a missing
    /// encoder, an unwritable folder — left the app in a state whose only button was a retry its
    /// own guard refuses, so the way to record again was to open Settings and find Recovery.
    ///
    /// When any part of the call survived, this is the same discard the other phases offer: the
    /// audio and its working files move to Recently Deleted for 24 hours instead of being
    /// destroyed. When nothing survived — the failure happened before a call existed — there is
    /// no file to keep and the state is simply cleared, which the reducer has always allowed and
    /// no screen ever asked for.
    func dismissFailure() {
        Task { await dismissFailureNow() }
    }

    private func dismissFailureNow() async {
        guard recorderState.phase == .failed else { return }
        if activeCallID != nil, activeSessionDirectory != nil || finalizedAudioURL != nil {
            await discardCurrentCall()
        } else {
            clearRecordingContext()
            apply(.discard)
        }
        errorMessage = nil
        errorDetails = nil
    }

    /// Clears a failure the audio did not survive and starts a new recording.
    ///
    /// The user is on the popover because a call went wrong while they were working, so the useful
    /// answer is the record button rather than a message about the button. If the cause is still
    /// there the new attempt fails the same way and says the same thing, which costs one line on
    /// screen and saves the trip through Settings either way.
    func startOverFromFailure() {
        Task {
            await dismissFailureNow()
            guard recorderState.phase == .idle else { return }
            await beginRecording(automatic: false)
        }
    }

    /// The per-recording state that belongs to the call now on screen.
    private func clearRecordingContext() {
        activeCallID = nil
        finalizedAudioURL = nil
        activeSessionDirectory = nil
        capturedSegments = []
        nextSegmentIndex = 1
        selectedParticipantIDs.removeAll()
        recordingStartedAt = nil
        recordedSecondsBeforePause = 0
        recordingPausedAt = nil
        screenshotsActiveForCurrentCall = false
        screenshotCapture.stop()
    }

    /// Gives up the recording the popover is showing, whichever state it is in.
    ///
    /// The trash control is drawn beside Stop, while the recording is still running, so the
    /// request has to stop the capture before anything can be given up: a running capture is
    /// still being written, and the state machine refuses to discard one. What the request means
    /// per state is `RecordingDiscard.intent(for:)`, and the live case is the one that used to
    /// fall through and leave the confirm's Discard button doing nothing at all.
    func discard() {
        switch RecordingDiscard.intent(for: recorderState.phase) {
        case .stopThenDiscard:
            captureQueue.enqueue { [weak self] in
                await self?.stopRecording(.person, discarding: true)
            }
        case .discardHeld:
            Task { await discardCurrentCall() }
        case .nothing:
            break
        }
    }

    /// Starts the popover's clock on the message just written, and stops it again on its own.
    ///
    /// The delay is long enough to read the sentence and finish looking at the row it is about, and
    /// short enough that a message cannot be mistaken for something that is still true an hour
    /// later. A second message replaces the first and restarts the clock.
    private func stampRecoveryMessage() {
        guard recoveryMessage != nil else {
            recoveryMessageAt = nil
            return
        }
        let stamp = Date()
        recoveryMessageAt = stamp
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(12))
            // Only the clock is cleared, and only if nothing newer has taken its place, so a
            // message written while this one was showing keeps its own full time on screen.
            if recoveryMessageAt == stamp { recoveryMessageAt = nil }
        }
    }

    /// Records that something was refused, and says why.
    ///
    /// The sentence may carry a redacted technical detail after a blank line, which is what a
    /// person copies into a report. The popover shows only the reason; the whole text is what
    /// Settings keeps.
    private func announceProblem(_ message: String) {
        recoveryMessage = message
        recoveryOutcome = .problem
    }

    func copyErrorDetails() {
        guard let errorDetails else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(errorDetails, forType: .string)
    }

    func retryBackgroundSave(for callID: CallID) {
        Task { await backgroundFinalization.retryFailed(callID) }
    }

    func copyBackgroundSaveError(for callID: CallID) {
        guard let failure = backgroundFailures.first(where: { $0.job.callID == callID }) else {
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(failure.message, forType: .string)
    }

    func confirmSpeaker(_ review: SpeakerReviewItem, participantID: ParticipantID) {
        Task {
            if let failure = await confirmSpeakerReview(review, participantID: participantID) {
                speakerReviewFailure = failure
            }
        }
    }

    func keepSpeakerUnknown(_ review: SpeakerReviewItem) {
        Task {
            if let failure = await keepSpeakerReviewUnknown(review) {
                speakerReviewFailure = failure
            }
        }
    }

    /// Takes the name off a voice the picture shows and puts it back among the cards.
    ///
    /// A call named on an earlier pass has no cards left, so a wrong name had nowhere to be
    /// corrected from: the picture showed the voice and the window offered nothing to do about it.
    /// The stored review is read whatever its state, which is what lets a voice decided months ago
    /// come back to review with one click.
    func returnSpeakerToReview(clusterID: SpeakerClusterID) {
        Task { await returnSpeakerToReviewNow(clusterID: clusterID) }
    }

    private func returnSpeakerToReviewNow(clusterID: SpeakerClusterID) async {
        guard let speakerStore else {
            speakerReviewFailure = Self.speakerReviewMessage(
                for: SpeakerReviewError.identityUnavailable,
                detail: "The voice profiles could not be opened."
            )
            return
        }
        do {
            guard let review = try await speakerStore.review(clusterID: clusterID) else {
                speakerReviewFailure = "This voice is no longer stored for its call."
                await refreshSpeakerReviews()
                return
            }
            if let failure = await reopenSpeakerReview(review) {
                speakerReviewFailure = failure
            }
        } catch {
            report(error, context: "Speaker Return From Timeline", category: .database)
            speakerReviewFailure = Self.speakerReviewMessage(
                for: error,
                detail: DiagnosticsReporter.redacted(error: String(reflecting: error))
            )
        }
        await refreshSpeakerReviews()
    }

    /// Moves the lines of one excerpt onto a person, whatever voice they were detected as.
    ///
    /// Detection returns whole voices, and a real call defeats it: two people on one headset come
    /// back as one voice and that voice is offered one name. The people who share it can be told
    /// apart by reading what they said, so this is the answer the window was missing.
    func assignSpeakerExcerpt(
        _ review: SpeakerReviewItem,
        excerpt: SpeakerReviewPlayback.Excerpt,
        participantID: ParticipantID
    ) {
        Task { await assignSpeakerExcerpt(review, excerpt: excerpt, participantID: participantID) }
    }

    func clearSpeakerExcerpt(_ review: SpeakerReviewItem, excerpt: SpeakerReviewPlayback.Excerpt) {
        Task { await clearSpeakerExcerpt(review, excerpt: excerpt) }
    }

    private func assignSpeakerExcerpt(
        _ review: SpeakerReviewItem,
        excerpt: SpeakerReviewPlayback.Excerpt,
        participantID: ParticipantID
    ) async {
        guard let store else { return }
        guard movingLineRanges.insert(excerpt.id).inserted else { return }
        defer { movingLineRanges.remove(excerpt.id) }
        do {
            try await store.saveSpeakerLineOverride(
                callID: review.callID,
                startMs: excerpt.startMs,
                endMs: excerpt.endMs,
                participantID: participantID
            )
            try await applyLineOverrides(callID: review.callID, store: store)
        } catch {
            report(error, context: "Speaker Line Assignment", category: .processing)
            speakerReviewFailure = Self.speakerReviewMessage(
                for: error,
                detail: DiagnosticsReporter.redacted(error: String(reflecting: error))
            )
        }
        await refreshSpeakerReviewEvidence()
    }

    private func clearSpeakerExcerpt(
        _ review: SpeakerReviewItem,
        excerpt: SpeakerReviewPlayback.Excerpt
    ) async {
        guard let store else { return }
        guard movingLineRanges.insert(excerpt.id).inserted else { return }
        defer { movingLineRanges.remove(excerpt.id) }
        do {
            try await store.removeSpeakerLineOverride(
                callID: review.callID,
                startMs: excerpt.startMs,
                endMs: excerpt.endMs
            )
            try await applyLineOverrides(callID: review.callID, store: store)
        } catch {
            report(error, context: "Speaker Line Assignment", category: .processing)
        }
        await refreshSpeakerReviewEvidence()
    }

    private func applyLineOverrides(callID: CallID, store: CallStore) async throws {
        _ = try await rewriteTranscript(
            callID: callID,
            store: store,
            renamingVoiceAt: nil,
            to: nil
        )
        try await refreshMetadata(from: store)
        await finalizeReviewedCallIfReady(callID, store: store)
    }

    /// The excerpts whose assignment is being written, so a second press cannot overlap the first.
    func isMovingSpeakerExcerpt(_ excerpt: SpeakerReviewPlayback.Excerpt) -> Bool {
        movingLineRanges.contains(excerpt.id)
    }

    func dismissSpeakerReviewFailure() {
        speakerReviewFailure = nil
    }

    func refreshSpeakerReviews() async {
        // A seeded card is put there by the renderer, and the window refreshes the list when it
        // appears, which would clear it and draw an empty queue over the state being reviewed.
        if previewSeededReviewCard { return }
        await refreshSpeakerAnalysisIssues()
        if speakerStore == nil {
            await retryVoiceIdentityNow()
        }
        guard let speakerStore else {
            speakerReviews = []
            return
        }
        do {
            speakerReviews = try await speakerStore.unresolvedReviews()
            await refreshSpeakerReviewEvidence()
        } catch {
            report(error, context: "Speaker Review Refresh", category: .database)
        }
    }

    /// One call's voices, read once: which voice is which, where each one spoke, and what to play.
    struct SpeakerCallReading {
        /// Every voice the window can draw, by cluster.
        var voices: [SpeakerClusterID: SpeakerReviewItem] = [:]
        /// The samples of every one of those voices, by cluster.
        var evidence: [SpeakerClusterID: SpeakerReviewPlayback.Evidence] = [:]
        var timeline = SpeakerTimeline(lanes: [], durationMs: 0)
        var audioURL: URL?
        var screenshots: [CallScreenshot] = []
    }

    /// Reads one call's voices for the window.
    ///
    /// Shared by the window's own load and by the invented call a render draws, so a render runs the
    /// rule the window runs rather than a kinder one of its own. The rule is that the samples of
    /// every voice the picture draws are loaded, not only the ones still waiting to be named: a
    /// named voice has no card until it is clicked, and the card it gets then reads its samples out
    /// of this evidence. Loading it for the waiting voices alone left a clicked name saying "Loading
    /// samples…" for ever on 2026-09-24, and a seed that built evidence for all of its own voices
    /// drew a picture in which that fault could not be seen.
    func speakerCallReading(
        callID: CallID,
        document: NormalizedTranscript,
        callDirectory: URL,
        waiting: [SpeakerReviewItem],
        everyVoice: [SpeakerReviewItem]?,
        overrides: [SpeakerLineOverride] = [],
        includeScreenshots: Bool = true
    ) -> SpeakerCallReading {
        let windowVoices = SpeakerReviewList.windowVoices(
            waiting: waiting,
            everyVoice: everyVoice
        )
        var reading = SpeakerCallReading()
        for voice in windowVoices { reading.voices[voice.clusterID] = voice }
        reading.timeline = SpeakerTimeline.build(
            segments: document.segments,
            reviews: windowVoices
        )
        reading.audioURL = SpeakerReviewPlayback.resolveAudio(
            callID: callID,
            callDirectory: callDirectory,
            recoverableArtifacts: recoverableArtifacts,
            fileExists: { FileManager.default.fileExists(atPath: $0.path) }
        )
        if includeScreenshots {
            reading.screenshots = ScreenshotArchive.read(in: callDirectory)
        }
        for voice in windowVoices {
            var item = SpeakerReviewPlayback.evidence(
                for: voice,
                transcript: document,
                callDirectory: callDirectory,
                recoverableArtifacts: recoverableArtifacts,
                fileExists: { FileManager.default.fileExists(atPath: $0.path) }
            )
            item.overrides = overrides
            reading.evidence[voice.clusterID] = item
        }
        return reading
    }

    func refreshSpeakerReviewEvidence() async {
        guard let store else {
            speakerReviewEvidence = [:]
            speakerVoiceCounts = [:]
            speakerTimelines = [:]
            speakerCallScreenshots = [:]
            speakerReviewCallIDs = []
            speakerCallAudioURLs = [:]
            speakerReviewLoadFailures = [:]
            speakerReviewsByCluster = [:]
            return
        }
        let grouped = Dictionary(grouping: speakerReviews, by: \.callID)
        // The popover holds five rows, and this window should not be limited to them: a call from
        // earlier in the week can still have a timeline and screenshots worth opening. Fifty is the
        // most the store offers and keeps the read bounded. The list itself is cheap: it is one
        // query, and the timeline of the call the window actually shows is loaded on its own below.
        let reviewCalls = (try? await store.recentCalls(limit: 50)) ?? recentCalls
        let recent = reviewCalls.filter(\.hasTranscript).map(\.id)
        let pending = grouped.keys.sorted {
            (grouped[$0]?.first?.createdAt ?? .distantPast)
                > (grouped[$1]?.first?.createdAt ?? .distantPast)
        }
        var candidateIDs: [CallID] = []
        // A voice waiting for a name comes first: that is what the Review Speakers row opens.
        // Recent calls follow it, so a finished call's timeline is still reachable in one window.
        for callID in pending + recent
        where !candidateIDs.contains(callID) {
            candidateIDs.append(callID)
        }
        speakerReviewCallIDs = candidateIDs

        // Only the calls with a voice waiting need their cards' samples in memory. A finished call
        // is loaded when the person chooses it, which is also the only time its Screenshots folder
        // is read; an hour of pictures is thousands of entries, and doing that for fifty calls on
        // every window open would make the chooser itself slow.
        var evidence: [SpeakerClusterID: SpeakerReviewPlayback.Evidence] = [:]
        var dates = Self.speakerReviewDates(for: reviewCalls)
        var voiceCounts: [CallID: SpeakerVoiceCount] = [:]
        var timelines: [CallID: SpeakerTimeline] = [:]
        var audioURLs: [CallID: URL] = [:]
        var byCluster: [SpeakerClusterID: SpeakerReviewItem] = [:]
        let refreshedCalls = Set(grouped.keys)
        for (callID, reviews) in grouped {
            do {
                guard
                    let reading = try await readSpeakerCall(
                        callID,
                        waiting: reviews,
                        includeScreenshots: false
                    )
                else {
                    continue
                }
                byCluster.merge(reading.voices) { _, new in new }
                evidence.merge(reading.evidence) { _, new in new }
                timelines[callID] = reading.timeline
                audioURLs[callID] = reading.audioURL
                dates[callID] = reading.startedAt
                voiceCounts[callID] = reading.count
                speakerReviewLoadFailures[callID] = nil
            } catch {
                speakerReviewLoadFailures[callID] = Self.speakerReviewLoadMessage(for: error)
                report(error, context: "Speaker Review Evidence", category: .processing)
            }
        }
        // A call the user opened is read on its own, including one whose voices are all named and
        // which therefore has no entry in grouped. This refresh used to replace the per-call maps
        // with the pending calls alone, dropping the open call's timeline, recording, and voice
        // count while leaving its screenshots in place: the window kept the roster and the
        // screenshot track but lost every voice row. Preserve unread entries still in the chooser.
        let listedCalls = Set(candidateIDs)
        speakerTimelines = Self.mergedSpeakerCallData(
            keeping: speakerTimelines,
            refreshed: timelines,
            refreshedCalls: refreshedCalls,
            listedCalls: listedCalls
        )
        speakerCallAudioURLs = Self.mergedSpeakerCallData(
            keeping: speakerCallAudioURLs,
            refreshed: audioURLs,
            refreshedCalls: refreshedCalls,
            listedCalls: listedCalls
        )
        speakerVoiceCounts = Self.mergedSpeakerCallData(
            keeping: speakerVoiceCounts,
            refreshed: voiceCounts,
            refreshedCalls: refreshedCalls,
            listedCalls: listedCalls
        )
        // The samples and the review rows behind a clicked name are read by the call's own load and
        // are keyed by voice rather than by call. A voice on a call the refresh did not read is
        // kept too, or clicking a named row above would open a card that waits for samples for
        // ever.
        let preservedClusters = Set(
            speakerReviewsByCluster.compactMap { clusterID, voice in
                listedCalls.contains(voice.callID) && !refreshedCalls.contains(voice.callID)
                    ? clusterID : nil
            }
        )
        speakerReviewEvidence = Self.mergedSpeakerVoiceData(
            keeping: speakerReviewEvidence,
            keptClusters: preservedClusters,
            refreshed: evidence
        )
        speakerReviewsByCluster = Self.mergedSpeakerVoiceData(
            keeping: speakerReviewsByCluster,
            keptClusters: preservedClusters,
            refreshed: byCluster
        )
        speakerReviewCallDates = dates
    }

    /// One call's cached read beside the fresh reads of the calls still waiting for a name.
    ///
    /// A refreshed call replaces its old entry, including when its read failed and it now has
    /// none, so a broken timeline is not described by stale rows. A call the refresh did not read
    /// keeps the entry the window loaded for it, which is what makes a fully named call stay on
    /// screen while the review list reloads.
    nonisolated static func mergedSpeakerCallData<Value>(
        keeping loaded: [CallID: Value],
        refreshed: [CallID: Value],
        refreshedCalls: Set<CallID>,
        listedCalls: Set<CallID>
    ) -> [CallID: Value] {
        var merged = loaded.filter {
            listedCalls.contains($0.key) && !refreshedCalls.contains($0.key)
        }
        for (callID, value) in refreshed where listedCalls.contains(callID) {
            merged[callID] = value
        }
        return merged
    }

    /// The same rule for the data keyed by voice.
    nonisolated static func mergedSpeakerVoiceData<Value>(
        keeping loaded: [SpeakerClusterID: Value],
        keptClusters: Set<SpeakerClusterID>,
        refreshed: [SpeakerClusterID: Value]
    ) -> [SpeakerClusterID: Value] {
        var merged = loaded.filter { keptClusters.contains($0.key) }
        merged.merge(refreshed) { _, new in new }
        return merged
    }

    /// Dates for the chooser must include named calls beyond the five menu-bar recents.
    nonisolated static func speakerReviewDates(for calls: [RecentCallSummary]) -> [CallID: Date] {
        Dictionary(calls.map { ($0.id, $0.startedAt) }, uniquingKeysWith: { first, _ in first })
    }

    /// Reads the timeline, samples, and screen photographs of one call.
    ///
    /// The window shows one call at a time, so this is the read that follows the chooser rather
    /// than a walk over the library. It also refreshes a call after a name was changed, which is
    /// why it can be asked for a call with no waiting voices.
    func loadSpeakerReviewCall(_ callID: CallID) async {
        guard let store else { return }
        let waiting = speakerReviews.filter { $0.callID == callID }
        do {
            guard
                let reading = try await readSpeakerCall(
                    callID,
                    waiting: waiting,
                    includeScreenshots: true
                )
            else { return }
            speakerReviewEvidence.merge(reading.evidence) { _, new in new }
            speakerReviewsByCluster.merge(reading.voices) { _, new in new }
            speakerReviewCallDates[callID] = reading.startedAt
            speakerVoiceCounts[callID] = reading.count
            speakerTimelines[callID] = reading.timeline
            speakerCallAudioURLs[callID] = reading.audioURL
            speakerCallScreenshots[callID] = reading.screenshots
            speakerReviewLoadFailures[callID] = nil
        } catch {
            speakerReviewLoadFailures[callID] = Self.speakerReviewLoadMessage(for: error)
            report(error, context: "Speaker Review Call", category: .processing)
        }
    }

    /// A sentence for a call whose timeline or samples could not be read.
    private static func speakerReviewLoadMessage(for error: Error) -> String {
        if error is DecodingError {
            return "This call's transcript is saved in a shape this version cannot read."
        }
        let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return message.isEmpty ? "This call's transcript could not be read." : message
    }

    private struct SpeakerCallSource {
        let voices: [SpeakerClusterID: SpeakerReviewItem]
        let evidence: [SpeakerClusterID: SpeakerReviewPlayback.Evidence]
        let timeline: SpeakerTimeline
        let audioURL: URL?
        let screenshots: [CallScreenshot]
        let count: SpeakerVoiceCount
        let startedAt: Date
    }

    private func readSpeakerCall(
        _ callID: CallID,
        waiting: [SpeakerReviewItem],
        includeScreenshots: Bool
    ) async throws -> SpeakerCallSource? {
        guard
            let store,
            let call = try await store.call(id: callID),
            let transcript = try await store.transcript(for: callID)
        else { return nil }
        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: URL(filePath: transcript.jsonPath))
        )
        // How many voices this call was separated into, read from the transcript itself. The list
        // of reviews holds only the voices still waiting, so a call with fourteen voices and one
        // left used to report one voice detected.
        //
        // The voices still waiting are counted as unnamed even when their lines carry a name:
        // moving one line of a voice onto a person does not name the voice.
        let count = SpeakerVoiceCount.counting(
            document.segments,
            waiting: Set(waiting.map(\.speakerIndex))
        )
        let callDirectory = call.audioPath
            .map { URL(filePath: $0).deletingLastPathComponent() }
            ?? URL(filePath: transcript.jsonPath).deletingLastPathComponent()
        let everyVoice = try? await speakerStore?.reviews(for: callID)
        let overrides = (try? await store.speakerLineOverrides(callID: callID)) ?? []
        let reading = speakerCallReading(
            callID: callID,
            document: document,
            callDirectory: callDirectory,
            waiting: waiting,
            everyVoice: everyVoice,
            overrides: overrides,
            includeScreenshots: includeScreenshots
        )
        return SpeakerCallSource(
            voices: reading.voices,
            evidence: reading.evidence,
            timeline: reading.timeline,
            audioURL: reading.audioURL,
            screenshots: reading.screenshots,
            count: count,
            startedAt: call.startedAt
        )
    }

    func voiceProfileSummary(for participantID: ParticipantID) -> VoiceProfileSummary? {
        voiceProfileSummaries.first { $0.participantID == participantID }
    }

    func resetVoiceProfile(for participantID: ParticipantID) {
        Task { await resetVoiceProfileNow(for: participantID) }
    }

    func restoreVoiceProfile(for participantID: ParticipantID) {
        Task { await restoreVoiceProfileNow(for: participantID) }
    }

    func retryVoiceIdentity() {
        Task { await retryVoiceIdentityNow() }
    }

    /// Re-reads the Screen Recording grant.
    ///
    /// macOS reads the grant when a process starts, so a permission turned on while the app is
    /// running does not take effect until it restarts. Re-reading is still worth doing, because it
    /// is what turns the card's own claim into a fact: the user who grants it and comes back sees
    /// whether the system has accepted it, instead of being told to restart with no way to check.
    func refreshScreenRecordingPermission() {
        screenRecordingGranted = CGPreflightScreenCaptureAccess()
        syncScreenshotCapture()
    }

    /// Opens the Screen Recording pane of System Settings.
    ///
    /// The card cannot grant the permission, and a sentence telling the user to find a pane by hand
    /// is a sentence that loses them. This lands on the exact pane.
    func openScreenRecordingSettings() {
        guard let url = URL(string: ScreenRecordingPermission.settingsURL) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Opens the Microphone pane of System Settings.
    ///
    /// The same reason the Screen Recording card opens its own pane: a sentence telling the user to
    /// find a switch by hand is a sentence that loses them.
    func openMicrophoneSettings() {
        guard let url = URL(string: MicrophoneCheck.settingsURL) else { return }
        NSWorkspace.shared.open(url)
    }

    /// The card the popover draws while a call would be recorded without the person's own side.
    ///
    /// Nil while the microphone is granted, and nil on a Mac with no audio input at all: that Mac
    /// records the other side by design, which the Recording settings say in their own row.
    var microphoneNotice: (title: String, message: String)? {
        guard !microphoneGranted, !audioDevices.microphones.isEmpty else { return nil }
        return MicrophonePermission.notice()
    }

    /// Re-reads the microphone grant.
    ///
    /// Unlike Screen Recording, this one is read when a capture starts, so a grant made in System
    /// Settings is in force for the next recording without a restart: re-reading it when the app
    /// comes forward is what takes the card away as soon as the switch is turned on.
    func refreshMicrophonePermission() {
        guard !Self.isPreviewMode else { return }
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// Asks for the microphone where it is used, and reports what macOS answered.
    ///
    /// The grant was never asked for by this app: ScreenCaptureKit reports the microphone as a
    /// track it could not fill, and a person finds out by listening to a recording of one side.
    /// Asking at the start of a recording is the one moment the prompt makes sense, and an already
    /// answered state is answered here without a prompt.
    @discardableResult
    func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            microphoneGranted = true
        case .notDetermined:
            microphoneGranted = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            microphoneGranted = false
        }
        return microphoneGranted
    }

    /// Clears the microphone record and asks again, the way the Screen Recording card does.
    ///
    /// A grant belongs to the copy that asked for it, and this app replaces itself when it updates.
    /// A switch that is on in the pane can belong to a copy that is gone, and the pane then offers
    /// nothing to turn on: the record is what has to go.
    func resetMicrophonePermission() {
        guard !isCaptureBusy else {
            errorMessage = Self.captureBusyMessage
            return
        }
        guard let identifier = Bundle.main.bundleIdentifier else {
            errorMessage = "Call Recorder cannot read its own identifier, so the permission "
                + "record cannot be cleared. Turn it off and on again in System Settings instead."
            return
        }
        do {
            let result = try ProcessRunner.runChecked(
                executable: MicrophonePermission.resetExecutable,
                arguments: MicrophonePermission.resetArguments(bundleIdentifier: identifier)
            )
            Logger(subsystem: "local.callrecorder.app", category: "capture")
                .notice(
                    "the microphone record was cleared: \(result.standardOutput, privacy: .public)"
                )
        } catch {
            report(error, context: "Microphone reset", category: .capture)
            errorMessage = "The permission record could not be cleared. "
                + error.localizedDescription
            return
        }
        Task { _ = await requestMicrophoneAccess() }
    }

    /// Clears the Screen Recording record this app's identifier holds, then asks again.
    ///
    /// macOS ties the grant to the exact copy that asked for it, and this app replaces itself when
    /// it updates. The copy that asked is then gone: the switch in System Settings stays on, and
    /// the copy that is running is refused with "the user declined TCCs". That is the state in
    /// which the card's instructions lead nowhere, and the record is the thing that has to go.
    /// Asking again is what lists the running copy in the pane with a switch of its own; the grant
    /// itself is read when the app next starts, which is why the card offers a restart with it.
    func resetScreenRecordingPermission() {
        guard !isCaptureBusy else {
            errorMessage = Self.captureBusyMessage
            return
        }
        guard let identifier = Bundle.main.bundleIdentifier else {
            errorMessage = "Call Recorder cannot read its own identifier, so the permission "
                + "record cannot be cleared. Turn it off and on again in System Settings instead."
            return
        }
        do {
            let result = try ProcessRunner.runChecked(
                executable: ScreenRecordingPermission.resetExecutable,
                arguments: ScreenRecordingPermission.resetArguments(bundleIdentifier: identifier)
            )
            Logger(subsystem: "local.callrecorder.app", category: "capture")
                .notice(
                    "the Screen Recording record was cleared: \(result.standardOutput, privacy: .public)"
                )
        } catch {
            report(error, context: "Screen Recording reset", category: .capture)
            errorMessage = "The permission record could not be cleared. "
                + error.localizedDescription
            return
        }
        screenRecordingAskedAgain = true
        // The request is what puts this copy in the pane: macOS keeps a record for the app that
        // asked, and the one that was just removed is no longer it.
        screenRecordingGranted = CGRequestScreenCaptureAccess()
        syncScreenshotCapture()
    }

    /// Quits the app and opens it again.
    ///
    /// The grant is read when a process starts, so a permission just turned on is in force at the
    /// next launch and not this one. A menu bar app has no window to close and reopen, and a quit
    /// leaves the person looking for it in Applications; this is a quit with an open after it,
    /// arranged the same way the updater arranges one.
    func restart() {
        // A call being recorded is the one thing a restart would spoil, and the audio of a call
        // still being captured is not on disk in a form anything could put back. A capture that is
        // starting and a level check hold the same devices, so they are waited for too.
        guard !isCaptureBusy else {
            errorMessage = Self.captureBusyMessage
            return
        }
        let log = Self.restartLogURL
        try? FileManager.default.createDirectory(
            at: log.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard AppRelaunch.schedule(bundle: Bundle.main.bundleURL, log: log) else {
            errorMessage = "Call Recorder could not arrange to open itself again. Quit it from "
                + "the menu, then open it again to pick the permission up."
            return
        }
        NSApplication.shared.terminate(nil)
    }

    /// Where a restart that could not open the app again is written.
    ///
    /// Beside the updater's log, because it is the same kind of line: a quit with an open after
    /// it that did not complete, which is otherwise invisible once the app is no longer running.
    private static var restartLogURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/CallRecorder/restart.log")
    }

    /// The login keychain locks with the screen, so reading the voiceprint key fails while the
    /// Mac is locked and works again after the user comes back. Retrying on unlock saves a manual
    /// click and heals a session that started before the first unlock.
    private func observeSessionUnlock() {
        guard sessionUnlockObserver == nil else { return }
        sessionUnlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.speakerStore == nil else { return }
                self.retryVoiceIdentity()
            }
        }
    }

    /// Installs an update that is waiting, as the app quits.
    ///
    /// The swap needs the bundle to be idle, and quitting is the one moment the app is not using
    /// it. The notification arrives on the main thread, so the filesystem work runs to completion
    /// here; work handed to a task at this point would not be guaranteed to start at all.
    private func observeApplicationTermination() {
        guard appTerminationObserver == nil else { return }
        appTerminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appUpdater.applyStagedOnExit()
            }
        }
    }

    /// Re-reads both permission grants when the app comes forward.
    ///
    /// The microphone was never asked for by this app until it started a capture, and the person
    /// meets its card after the fact. The switch that answers it lives in System Settings, so the
    /// moment they come back is the moment to look again: the card goes away by itself instead of
    /// waiting for the next launch.
    private func observeApplicationActivation() {
        guard appActivationObserver == nil else { return }
        appActivationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshScreenRecordingPermission()
                self.refreshMicrophonePermission()
            }
        }
    }

    func checkSpeakerRuntime() async {
        guard !checkingSpeakerRuntime else { return }
        checkingSpeakerRuntime = true
        defer { checkingSpeakerRuntime = false }
        speakerModelsNeedDownloading = false
        do {
            guard let diarizer else { throw DiarizerError.runtimeUnavailable }
            let check = Diarizer(
                python: diarizer.python,
                script: diarizer.script,
                ffmpeg: diarizer.ffmpeg,
                timeout: 60
            )
            try await Task.detached { try check.check() }.value
            speakerRuntimeMessage = "Local speaker model is ready."
        } catch {
            speakerRuntimeMessage = error.localizedDescription
            speakerModelsNeedDownloading =
                (error as? DiarizerError)?.isMissingModelsFromCache ?? false
            report(error, context: "Speaker Runtime Check", category: .models)
        }
    }

    /// Fetches the speaker models the local cache does not hold, then checks again.
    ///
    /// A check that fails because the models are not on this Mac is the one failure of that check
    /// the app can answer by itself: the models are data, they are fetched into the same cache a
    /// run reads, and the person has asked for speaker detection by asking for this. The Python
    /// environment is not touched: which packages are installed and where is the setup the check
    /// reports on, and installing a few gigabytes of torch unasked is not this button's business.
    func downloadSpeakerModels() async {
        guard !downloadingSpeakerModels, !checkingSpeakerRuntime else { return }
        downloadingSpeakerModels = true
        defer { downloadingSpeakerModels = false }
        do {
            guard let diarizer else { throw DiarizerError.runtimeUnavailable }
            let download = Diarizer(
                python: diarizer.python,
                script: diarizer.script,
                ffmpeg: diarizer.ffmpeg
            )
            try await Task.detached { try download.downloadModels() }.value
        } catch {
            // The check's own sentence is left alone: what failed here is the fetch, and the
            // models are still missing afterwards, so the button stays offered.
            speakerRuntimeMessage = "The speaker models could not be downloaded. "
                + error.localizedDescription
            report(error, context: "Speaker Model Download", category: .models)
            return
        }
        await checkSpeakerRuntime()
    }

    func chooseSpeakerPython() {
        let panel = NSOpenPanel()
        panel.title = "Choose the Python executable with pyannote.audio installed"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.showsHiddenFiles = true
        panel.prompt = "Use Environment"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard !Self.isPreviewMode else { return }
        defaults.set(url.path, forKey: "speaker-python")
        // One environment serves both jobs now, so the choice is not only the speaker script's: the
        // reader is moved onto it as well. Without this, a Mac whose pyannote environment is the
        // only one it has would go on reporting the app's own folder, and offer to build a second
        // environment beside the one the person just chose.
        let chosen = SpeechRuntimeRequirement.python(
            applicationDirectory: applicationDirectory,
            defaults: defaults
        )
        speechRuntime.use(python: chosen)
        let engine = qwenEngine
        Task { await engine.use(python: chosen) }
        Task { await checkSpeakerRuntime() }
    }

    func retrySpeakerAnalysis(for callID: CallID) async {
        guard let store else { return }
        do {
            if let item = try artifactRecovery.items().first(where: { $0.callID == callID }) {
                try artifactRecovery.restore(item.callID)
            }
            // The store refuses a second request while a pass is queued or running, which is what
            // keeps a retry from interrupting work in flight. Reporting that refusal as an error is
            // what left "Retry Speaker Detection" on the 2026-09-18 14:01 call as the app's last
            // error for five days, while the job it named finished on its own and the call was
            // fine. Someone who just pressed the button is told the work is under way instead.
            let request = try await store.requestSpeakerAnalysis(callID: callID)
            try await refreshMetadata(from: store)
            switch request {
            case .queued:
                recoveryMessage = "Speaker detection queued."
                await processor?.processNext()
            case .alreadyUnderway:
                recoveryMessage = "The voices of this call are already being separated."
            }
        } catch {
            report(error, context: "Retry Speaker Detection", category: .processing)
        }
    }

    /// Separates the voices of one call again, into the number of voices a person counted.
    ///
    /// The detector answers exactly the number it is given, so this is the fix for a call whose
    /// voices came out wrong in either direction: two voices where one person spoke, or one voice
    /// holding two people. The number is remembered for this call while the app runs, and the
    /// transcript is written again from the new separation. A number can only be answered by the
    /// count-aware detector, so this is the one that runs here, and it takes longer than the
    /// separation a call is recorded with.
    func redetectSpeakers(for callID: CallID, voices: Int) async {
        guard voices >= 1 else { return }
        speakerCountOverrides[callID] = voices
        await retrySpeakerAnalysis(for: callID)
    }

    func openTranscript(for callID: CallID) {
        Task {
            guard let store else { return }
            do {
                guard let record = try await store.transcriptFileRecord(for: callID) else { return }
                let recorded = URL(filePath: record.markdownPath)
                if !record.markdownPath.isEmpty,
                    FileManager.default.fileExists(atPath: recorded.path) {
                    NSWorkspace.shared.open(recorded)
                    return
                }
                // The row outlived its file: cleanup removed the working folder the path named
                // and the row was never repointed at the promoted file. Writing the file back
                // is what makes Open do what the row says, and the saved text is enough to
                // rebuild it.
                switch await restoreTranscriptFile(for: record, store: store) {
                case let .writtenBack(url), let .repointed(url):
                    NSWorkspace.shared.open(url)
                case .noSpeech:
                    announceProblem(
                        "This call captured no speech, so there is no transcript file to open. "
                            + "The row stays, and Copy still takes the saved text."
                    )
                case .failed:
                    announceProblem(
                        "The transcript file for this call could not be written back. "
                            + "The detail is in the Recovery pane."
                    )
                }
            } catch { report(error, context: "Open Transcript") }
        }
    }

    private func refreshSpeakerAnalysisIssues() async {
        guard let store else { return }
        do {
            let jobs = try await store.processingJobs()
            let events = try await store.recentProcessingEvents(limit: 100)
            let recovery = try artifactRecovery.items()
            var issues: [SpeakerAnalysisIssue] = []
            for call in try await store.recentCalls(limit: 50) where call.hasTranscript {
                guard let record = try await store.transcript(for: call.id),
                      let storedCall = try await store.call(id: call.id) else { continue }
                let document = try JSONDecoder().decode(
                    NormalizedTranscript.self, from: Data(contentsOf: URL(filePath: record.jsonPath))
                )
                let job = jobs.first { $0.callID == call.id }
                guard document.needsSpeakerDetection || (job?.stage == .diarizing && job?.executionState == .failed) else { continue }
                let directory = storedCall.audioPath.map { URL(filePath: $0).deletingLastPathComponent() }
                let name = document.segments.contains { $0.source == .system } ? "system.m4a" : "call.m4a"
                let candidates = [
                    directory?.appending(path: name),
                    recovery.first { $0.callID == call.id }?.payloadDirectory.appending(path: name),
                ]
                let hasAudio = candidates.compactMap { $0 }.contains { FileManager.default.fileExists(atPath: $0.path) }
                let busy = job?.executionState == .pending || job?.executionState == .running
                let event = events.first { $0.callID == call.id && $0.stage == .diarizing }
                // A separation that could not open the stored voice profiles failed for a reason
                // that goes away when they are opened, and the record says so in the words the
                // error carries. Any other failure is left alone: guessing that a call failed for
                // want of the key would start work nobody asked for.
                issues.append(SpeakerAnalysisIssue(
                    callID: call.id, startedAt: call.startedAt, canRetry: hasAudio && !busy,
                    audioAvailable: hasAudio,
                    waitedForVoiceIdentity: SpeakerAnalysisIssue.waitedForVoiceIdentity(
                        details: event?.details,
                        summary: event?.summary,
                    ),
                    message: busy ? "Detecting speakers…" : hasAudio
                        ? "Speaker detection failed. Audio and text are safe."
                        : "Speaker labels are missing. The original audio is no longer available.",
                    details: event?.details ?? event?.summary,
                ))
            }
            speakerAnalysisIssues = issues
        } catch { report(error, context: "Speaker Analysis Status", category: .processing) }
    }

    func addParticipant(_ name: String) async {
        guard let store else { return }
        do {
            let participant = try await store.upsertParticipant(name: name)
            participants = try await store.listParticipants()
            selectedParticipantIDs.insert(participant.id)
        } catch {
            report(error, context: "Participant Add")
        }
    }

    /// Adds a person with the profile details in one step, so role, company, and email can be
    /// captured while the user still has them. Returns nil when the save failed.
    @discardableResult
    func createParticipant(
        name: String,
        role: String,
        company: String,
        email: String
    ) async -> Participant? {
        guard let store else { return nil }
        do {
            let created = try await store.upsertParticipant(name: name)
            let hasProfile = !role.isEmpty || !company.isEmpty || !email.isEmpty
            let participant = hasProfile
                ? try await store.updateParticipant(
                    id: created.id, name: name, role: role, company: company, email: email
                )
                : created
            participants = try await store.listParticipants()
            selectedParticipantIDs.insert(participant.id)
            return participant
        } catch {
            report(error, context: "Participant Add")
            return nil
        }
    }

    func updateParticipant(
        _ participant: Participant,
        name: String,
        role: String,
        company: String,
        email: String
    ) async -> Bool {
        guard let store else { return false }
        do {
            _ = try await store.updateParticipant(
                id: participant.id,
                name: name,
                role: role,
                company: company,
                email: email
            )
            participants = try await store.listParticipants()
            return true
        } catch {
            report(error, context: "Participant Update")
            return false
        }
    }

    func copyTranscript(for call: RecentCallSummary) {
        guard call.hasTranscript, let store else { return }
        Task {
            do {
                let record = try await store.transcript(for: call.id)
                let markdown = record.flatMap { record in
                    try? String(contentsOf: URL(filePath: record.markdownPath), encoding: .utf8)
                }
                let normalizedJSON = record.flatMap { record in
                    try? Data(contentsOf: URL(filePath: record.jsonPath))
                }
                let exported = TranscriptExport.text(
                    storedMarkdown: markdown,
                    normalizedJSON: normalizedJSON,
                    addsTimestamps: settings.exportTimestamps
                )
                let transcript: String?
                if let exported {
                    transcript = exported
                } else {
                    transcript = try await store.transcriptText(for: call.id)
                }
                guard let transcript else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(transcript, forType: .string)
                copiedTranscriptCallID = call.id
                try? await Task.sleep(for: .seconds(2))
                if copiedTranscriptCallID == call.id { copiedTranscriptCallID = nil }
            } catch {
                report(error, context: "Copy Transcript")
            }
        }
    }

    func addGlossaryTerm(preferred: String, aliases: [String]) async {
        guard let store else { return }
        do {
            _ = try await store.upsertGlossaryTerm(preferred: preferred, aliases: aliases)
            glossary = try await store.listGlossaryTerms()
        } catch {
            report(error, context: "Vocabulary Update")
        }
    }

    func deleteGlossaryTerm(_ term: GlossaryTerm) async {
        guard let store else { return }
        do {
            try await store.deleteGlossaryTerm(id: term.id)
            glossary = try await store.listGlossaryTerms()
        } catch {
            report(error, context: "Vocabulary Delete")
        }
    }

    /// Refreshes the model files on launch and then every few hours.
    ///
    /// A model file is only read while a call is being transcribed, so the pass stands aside
    /// whenever that is happening. The check costs a few short requests; a download only starts
    /// when a published hash differs from the hash recorded for the installed file.
    func startModelMaintenance() {
        Logger(subsystem: "local.callrecorder.app", category: "models")
            .notice("model maintenance requested")
        setSupportingModelBusyGuard()
        guard modelMaintenanceTask == nil else { return }
        modelMaintenanceTask = Task { [weak self] in
            // Let the app finish starting up before touching the network.
            try? await Task.sleep(for: .seconds(90))
            while !Task.isCancelled {
                guard let self else { return }
                if self.settings.automaticModelUpdatesEnabled {
                    await self.supportingManager.performAutomaticPass()
                }
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
    }

    /// Tells the supporting-model manager when the app is using a model file.
    private func setSupportingModelBusyGuard() {
        supportingManager.isBusy = { [weak self] in
            guard let self else { return true }
            return self.isModelInUse
        }
    }

    /// The folder holding the local embedding model that transcript search uses.
    var embeddingModelDirectory: URL {
        applicationDirectory.appending(path: "models/embeddinggemma")
    }

    /// Whether the embedding model is installed and complete.
    ///
    /// The manager answers from the files themselves. A folder that merely exists used to count as
    /// installed, so a download that stopped half way read as ready.
    var embeddingModelIsInstalled: Bool {
        guard let model = supportingManager.models.first else { return false }
        return supportingManager.state(for: model).isInstalled
    }

    /// True while a recording is running or a transcript is being produced.
    ///
    /// These are the phases that read the model files or put a recording at risk. Waiting for a
    /// person to choose participants is not one of them: nothing is reading the models then.
    var isModelInUse: Bool {
        switch recorderState.phase {
        case .recording, .paused, .finalizing, .transcribing, .indexing: true
        case .idle, .awaitingParticipants, .failed: false
        }
    }

    func refreshMetadata() async {
        guard let store else {
            errorMessage = "The local database could not be opened."
            return
        }
        do {
            try await refreshMetadata(from: store)
        } catch {
            report(error, context: "Metadata Refresh", category: .database)
        }
    }

    /// Closes queued indexing jobs whose index has already been built.
    ///
    /// A repair that rewrites and re-indexes a saved transcript does the whole job the queue was
    /// waiting for, and used to leave the row behind. The queue then reported work that was
    /// finished, which is what put 47 calls in the Recovery pane as still processing, and draining
    /// that queue would have re-read every transcript only to fail on the stage after indexing for
    /// every call whose audio had already been cleaned up. The count is logged so the repair is
    /// visible from outside the app, and a failure here is reported rather than swallowed: it is
    /// housekeeping, not a reason to stop the launch.
    private func settleCompletedIndexingJobsNow() async {
        guard let store else { return }
        do {
            let settled = try await store.settleCompletedIndexingJobs()
            guard settled > 0 else { return }
            Logger(subsystem: "local.callrecorder.app", category: "recovery")
                .notice("closed \(settled, privacy: .public) indexing job(s) whose index was already built")
            processingJobs = try await store.processingJobs()
        } catch {
            report(error, context: "Settle Indexing Jobs", category: .recovery)
        }
    }

    func retryProcessing(_ job: ProcessingJob) async {
        guard let store else { return }
        do {
            try await store.retryProcessingJob(callID: job.callID)
            processingJobs = try await store.processingJobs()
            recoveryMessage = "Retry queued."
            await processor?.processNext()
        } catch {
            report(error, context: "Retry Processing", category: .recovery)
        }
    }

    /// Ends the stage that is running now.
    ///
    /// The stage ends its own process, and the job goes back to the queue with the audio and every
    /// finished stage intact. Nothing starts again on its own: a stage that was stopped for being
    /// stuck should not quietly begin again, so the popover carries the retry instead.
    func stopProcessing() {
        guard stoppableCallID != nil, let stageCancellation else { return }
        stageCancellation.cancel()
    }

    /// Starts the stopped call again, from the stage it was stopped at.
    func retryStoppedProcessing() {
        guard stoppedProcessingCallID != nil else { return }
        stoppedProcessingCallID = nil
        Task { await processor?.processNext() }
    }

    func dismissStoppedProcessing() {
        stoppedProcessingCallID = nil
    }

    /// Remembers a stage the user stopped, so the popover can offer the way back to it.
    private func processingStageWasCancelled(_ callID: CallID) async {
        stoppedProcessingCallID = callID
    }

    func runDatabaseCheck() async {
        guard let store else { return }
        do {
            let integrity = try await store.integrityReport()
            recoveryMessage = integrity.isHealthy
                ? "Database check passed."
                : "Database check found \(integrity.foreignKeyViolations.count) foreign-key issue(s)."
        } catch {
            report(error, context: "Database Check", category: .database)
        }
    }

    func createDatabaseBackup() async {
        guard let store else { return }
        do {
            let backup = try await store.createBackup(
                in: applicationDirectory.appending(path: "Backups", directoryHint: .isDirectory)
            )
            recoveryMessage = "Backup created: \(backup.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([backup])
        } catch {
            report(error, context: "Database Backup", category: .database)
        }
    }

    func exportDiagnostics() async {
        guard let store else { return }
        do {
            let directory = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: "Desktop/Call Recorder Diagnostics", directoryHint: .isDirectory)
            let version = Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? "development"
            let archive = try await DiagnosticsReporter.exportBundle(
                store: store,
                appVersion: version,
                modelVersions: supportingManager.models.compactMap { model in
                    supportingManager.state(for: model).isInstalled ? model.id : nil
                },
                to: directory
            )
            recoveryMessage = "Diagnostics exported: \(archive.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([archive])
        } catch {
            report(error, context: "Diagnostics Export", category: .recovery)
        }
    }

    /// Waits until the first read of the database has finished, or the deadline passes.
    ///
    /// Anything that runs outside the app's own startup, such as a repair started from the
    /// terminal, has to wait for that read. Otherwise it works from an empty library and reports
    /// success for having changed nothing.
    func waitForMetadata(timeout: TimeInterval = 30) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !metadataIsLoaded, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// What one pass of the glossary repair did.
    ///
    /// Returned rather than written straight to the surface, because the pass now runs for two
    /// callers that want opposite things from it: a button, which must always say what happened,
    /// and a launch, which is housekeeping and must stay silent unless it changed something.
    struct GlossaryRepairOutcome {
        let callsVisited: Int
        let changedCalls: Int
        let corrections: Int
        let failures: Int
        /// Lines the pass removed because the model wrote them and nobody said them.
        let artifactsRemoved: Int
        /// Transcripts the pass rewrote only to drop the glossary line an earlier version wrote.
        let glossaryLinesRemoved: Int
        /// Printed time ranges taken off the front of transcript paragraphs.
        let timestampsStripped: Int
        /// Turns joined into the paragraph above them, which is layout and not speech.
        let foldedLines: Int
        /// Words the pass removed because the recorder had written them down twice.
        let duplicatesRemoved: Int
        /// Ticket keys the pass wrote back onto numbers the decoder clipped or split in two.
        let ticketRepairs: Int
        /// Calls whose search index was rebuilt from the corrected text.
        let reindexed: Int

        var didChange: Bool { changedCalls > 0 }
    }

    /// Rewrites the saved transcripts when the glossary they were written under has changed.
    ///
    /// A term added through the Vocabulary pane or through MCP changes how future audio is
    /// decoded and nothing else, so every call already on disk keeps the spelling the model
    /// produced. A keyword search for the real name then returns nothing while reporting
    /// success. The repair existed but ran only when someone found the button, which meant a
    /// glossary could be improved and the library never learn about it.
    ///
    /// The rules that were applied are recorded, so the work is done once per change rather than
    /// on every start. This is the only repair here that rewrites files that already exist, and
    /// it is guarded against preview mode for that reason: a layout render reads the real
    /// library and must never write to it.
    /// Runs the pass when either rule set has moved: a glossary the library has not seen, or a
    /// not-speech rule it has not been cleaned with.
    ///
    /// One pass rather than two, because both rewrite the same files and both back them up first,
    /// so running them apart would write each transcript twice and leave two backup folders for one
    /// repair. Either rule moving is enough to make the pass worth walking the library for.
    private func reapplyTranscriptRulesIfNeeded() async {
        guard !Self.isPreviewMode, let store else { return }
        let fingerprint = GlossaryCorrector.fingerprint(of: glossary)
        let glossaryMoved = settings.appliedGlossaryFingerprint != fingerprint
        let artifactsMoved = settings.appliedArtifactRuleVersion != TranscriptArtifacts.ruleVersion
        guard glossaryMoved || artifactsMoved else { return }
        guard let outcome = await runTranscriptRepair(store: store) else { return }
        // Recorded even when nothing changed: the library and these rules now agree, and asking
        // again on the next launch would walk every transcript to learn the same thing.
        if glossaryMoved { settings.appliedGlossaryFingerprint = fingerprint }
        if artifactsMoved { settings.appliedArtifactRuleVersion = TranscriptArtifacts.ruleVersion }
        guard outcome.didChange || outcome.failures > 0 else { return }
        recoveryMessage = Self.glossaryRepairSummary(outcome)
    }

    /// What a repair changed, for the surface.
    static func glossaryRepairSummary(
        _ outcome: GlossaryRepairOutcome,
        dryRun: Bool = false
    ) -> String {
        // Nothing to do is a result, not a repair of nothing, and it is the answer most runs give.
        // Saying it in the same shape as a real repair would make every launch look like it had
        // found work to do.
        if outcome.changedCalls == 0, outcome.failures == 0 {
            return dryRun
                ? "Nothing to repair: every saved transcript already matches the glossary and the not-speech rules."
                : "Every saved transcript already matches the glossary and the not-speech rules."
        }
        let files = "transcript" + (outcome.changedCalls == 1 ? "" : "s")
        // Each count is one kind of work, and a pass can do any combination of them. Saying only
        // the first two would leave a pass that merely dropped a glossary line reporting that it
        // repaired files and changed nothing in them.
        var work: [String] = []
        if outcome.corrections > 0 {
            work.append(
                "\(outcome.corrections) spelling"
                    + (outcome.corrections == 1 ? "" : "s") + " fixed"
            )
        }
        if outcome.artifactsRemoved > 0 {
            // What a user has no other way to see. A line the model invented is invisible in a
            // long transcript, so reporting only the spellings would leave the larger half of the
            // repair unsaid.
            work.append(
                "\(outcome.artifactsRemoved) line"
                    + (outcome.artifactsRemoved == 1 ? "" : "s")
                    + " the model wrote but nobody said removed"
            )
        }
        if outcome.glossaryLinesRemoved > 0 {
            work.append(
                "the glossary line removed from \(outcome.glossaryLinesRemoved)"
                    + (outcome.glossaryLinesRemoved == 1 ? " file" : " files")
            )
        }
        if outcome.timestampsStripped > 0 {
            work.append(
                "\(outcome.timestampsStripped) printed timestamp"
                    + (outcome.timestampsStripped == 1 ? "" : "s") + " removed"
            )
        }
        if outcome.foldedLines > 0 {
            // Layout, not speech: the same words are in the file and it is shorter.
            work.append(
                "\(outcome.foldedLines) turn"
                    + (outcome.foldedLines == 1 ? "" : "s")
                    + " joined into the paragraph above"
            )
        }
        if outcome.duplicatesRemoved > 0 {
            // The half of the cleanup a person can see for themselves: the same sentence, written
            // once. It is the largest count a repair reports, and the only one that changes how
            // much of the call there is to read.
            work.append(
                "\(outcome.duplicatesRemoved) repeated word"
                    + (outcome.duplicatesRemoved == 1 ? "" : "s") + " removed"
            )
        }
        if outcome.ticketRepairs > 0 {
            // A key written back where the decoder clipped it or split it across two segments. The
            // call is read for its ticket numbers, so this is the count that makes the file
            // searchable for the thing it was about.
            work.append(
                "\(outcome.ticketRepairs) ticket number"
                    + (outcome.ticketRepairs == 1 ? "" : "s") + " written back in full"
            )
        }
        let result = work.isEmpty
            ? "no spellings and no invented lines"
            : Self.listed(work)
        let verb = dryRun ? "Would repair" : "Repaired"
        let head = "\(verb) \(outcome.changedCalls) \(files): \(result), and rebuilt the search index "
            + "for \(outcome.reindexed). "
        if dryRun {
            return head + "Nothing has been written."
        }
        return head + (outcome.failures == 0
            ? "Originals are in the Backups folder."
            : "\(outcome.failures) could not be repaired; see the repair report.")
    }

    /// Joins phrases the way a sentence reads: "a", "a and b", "a, b and c".
    private static func listed(_ phrases: [String]) -> String {
        guard let last = phrases.last else { return "" }
        guard phrases.count > 1 else { return last }
        return phrases.dropLast().joined(separator: ", ") + " and " + last
    }

    /// The line the repair report and the log carry, kept in one place so the two agree.
    static func glossaryRepairReport(
        visited: Int,
        changed: Int,
        failed: Int,
        corrections: Int,
        artifactsRemoved: Int = 0,
        glossaryLinesRemoved: Int = 0,
        timestampsStripped: Int = 0,
        foldedLines: Int = 0,
        duplicatesRemoved: Int = 0,
        ticketKeysRepaired: Int = 0,
        reindexed: Int = 0
    ) -> String {
        "visited \(visited), changed \(changed), unchanged \(visited - changed - failed), "
            + "failed \(failed), corrections \(corrections), "
            + "notSpeechRemoved \(artifactsRemoved), glossaryLinesRemoved \(glossaryLinesRemoved), "
            + "timestampsStripped \(timestampsStripped), "
            + "speakerTurnsFolded \(foldedLines), "
            + "repeatedWordsRemoved \(duplicatesRemoved), "
            + "ticketKeysRepaired \(ticketKeysRepaired), "
            + "reindexed \(reindexed)"
    }

    /// Counts what a cleanup would remove without removing it.
    ///
    /// The pass behind this rewrites every file it touches, so the surface offers the count first.
    /// A repair that rewrites a whole library is not something a person should accept blind, and
    /// the count is also the answer to "is anything wrong with my transcripts at all".
    func previewTranscriptCleanup() async {
        guard let store else { return }
        recoveryMessage = "Checking every saved transcript…"
        guard let outcome = await runTranscriptRepair(store: store, dryRun: true) else { return }
        recoveryMessage = Self.glossaryRepairSummary(outcome, dryRun: true)
    }

    /// Counts the files a no-speech cleanup would remove, for the row that offers it.
    ///
    /// The row reads the count, so the count has to be current when the pane is looked at rather
    /// than only after a launch. This is the same dry run the command line uses and it writes
    /// nothing.
    func refreshNoSpeechTranscriptCount() async {
        _ = await removeTranscriptsWithNoSpeech(dryRun: true)
    }

    /// Removes the no-speech files, then says what went and where the copies are.
    func confirmRemoveEmptyTranscripts() async {
        guard let outcome = await removeTranscriptsWithNoSpeech() else { return }
        guard outcome.didChange || outcome.failed > 0 else {
            recoveryMessage = "No transcript file held only written-over silence, so nothing was removed."
            return
        }
        let files = "file" + (outcome.removed == 1 ? "" : "s")
        var message = "Removed \(outcome.removed) \(files) that held nothing but words the model "
            + "wrote over silence. Each was copied into the Backups folder first."
        if outcome.failed > 0 {
            message += " \(outcome.failed) could not be removed; see the empty-transcript report."
        }
        recoveryMessage = message
    }

    /// Rewrites saved transcripts with the glossary as it stands now, then re-indexes them.
    ///
    /// The glossary only ever reached the model, so text written before a term was added keeps
    /// the spelling the model produced. That is why a keyword search for a real name can return
    /// nothing: the company name is stored as the mishearing, in every chunk, from every call.
    /// Re-applying the glossary to the saved files is what makes the existing library searchable.
    ///
    /// Every file that changes is copied into the Backups folder first, so a repair can be undone
    /// by hand, and the pass is safe to run again: a transcript that already reads correctly is
    /// reported as unchanged and is not rewritten.
    /// - Parameter dryRun: Reports what the pass would change and writes nothing, including when
    ///   it is called from the Recovery button. The button never asks for one; the command line
    ///   does, so a repair over a whole library can be read before it is run.
    func reapplyGlossaryToSavedTranscripts(dryRun: Bool = false) async {
        guard let store else { return }
        guard let outcome = await runTranscriptRepair(store: store, dryRun: dryRun) else { return }
        guard !dryRun else {
            recoveryMessage = Self.glossaryRepairSummary(outcome, dryRun: true)
            return
        }
        // Both marks move with the button too. A user who repairs by hand has the library and the
        // rules in agreement, and the next launch has no reason to walk every file.
        settings.appliedGlossaryFingerprint = GlossaryCorrector.fingerprint(of: glossary)
        settings.appliedArtifactRuleVersion = TranscriptArtifacts.ruleVersion
        guard outcome.didChange || outcome.failures > 0 else {
            recoveryMessage = "Every saved transcript already matches the glossary and the not-speech rules."
            return
        }
        recoveryMessage = Self.glossaryRepairSummary(outcome)
    }

    /// One pass over the library, shared by the button and the launch check.
    ///
    /// Returns nil when the library could not be read at all, which is the one case where the
    /// caller must not record the repair as done.
    /// - Parameter dryRun: Counts what would change without copying or writing anything.
    private func runTranscriptRepair(
        store: CallStore,
        dryRun: Bool = false
    ) async -> GlossaryRepairOutcome? {
        do {
            let callIDs = try await store.callIDsWithTranscripts()
            // Prepared once for the whole library. Building it per segment cost more than the
            // correction itself and left the repair running for minutes on a warm CPU.
            let matcher = GlossaryCorrector.matcher(for: glossary)
            var changedCalls = 0
            var visitCount = 0
            var failedCalls = 0
            var artifactsRemoved = 0
            var glossaryLinesRemoved = 0
            var timestampsStripped = 0
            var foldedLines = 0
            var duplicatesRemoved = 0
            var ticketRepairs = 0
            var reindexed = 0
            var failures: [String] = []
            var changedIDs: [CallID] = []
            var backupDirectory: URL?
            for callID in callIDs {
                // One unreadable call must not stop a library-wide repair. A failure is recorded
                // and the pass continues, because the alternative is a repair that silently
                // stops partway and reports success for the part it reached.
                do {
                    guard let record = try await store.transcript(for: callID) else { continue }
                    let corrected = try correctedTranscript(record, matcher: matcher)
                    // A transcript is worth rewriting when the glossary fixed a spelling in it or
                    // when it held a line nobody said. Both counts feed the report, so a pass that
                    // only removed artefacts does not look like a pass that did nothing.
                    guard corrected.changed else { continue }
                    // A dry run stops here, before anything is copied or written, so the report can
                    // be read first. It is the difference between knowing what a repair will do and
                    // finding out after it has done it, and the pass over a full library is the one
                    // place where that matters.
                    guard !dryRun else {
                        changedCalls += 1
                        visitCount += corrected.replacements
                        artifactsRemoved += corrected.artifacts.removedLines
                        if corrected.glossaryLineRemoved { glossaryLinesRemoved += 1 }
                        timestampsStripped += corrected.timestampsStripped
                        foldedLines += corrected.foldedLines
                        duplicatesRemoved += corrected.duplicatesRemoved
                        ticketRepairs += corrected.ticketRepairs
                        continue
                    }
                    if backupDirectory == nil {
                        backupDirectory = try makeGlossaryRepairBackupDirectory()
                    }
                    guard let backupDirectory else { continue }
                    try copyIntoBackup(record, directory: backupDirectory, callID: callID)
                    try writeCorrectedTranscript(corrected, record: record)
                    try await store.saveTranscript(corrected.record, queueIndexing: true)
                    changedCalls += 1
                    visitCount += corrected.replacements
                    artifactsRemoved += corrected.artifacts.removedLines
                    if corrected.glossaryLineRemoved { glossaryLinesRemoved += 1 }
                    timestampsStripped += corrected.timestampsStripped
                    foldedLines += corrected.foldedLines
                    duplicatesRemoved += corrected.duplicatesRemoved
                    ticketRepairs += corrected.ticketRepairs
                    changedIDs.append(callID)
                } catch {
                    failedCalls += 1
                    failures.append("\(callID.rawValue.uuidString): \(error)")
                }
            }

            // Rebuild the search index now rather than only marking the calls as owing one.
            //
            // `saveTranscript` writes the corrected text and queues the work in two ways: it marks
            // the call in `index_jobs`, and it stages a processing job that the background pipeline
            // drains on the next launch. The second half is what normally does the indexing, and it
            // needs the app to run. This pass can be run from a command line with no window, and it
            // can also be the only thing that ever runs when a call was left owing a pass by an
            // earlier version and its processing job is gone. Indexing here makes the repair
            // complete on its own, so what the user searches is the text the repair wrote.
            //
            // Calls already marked as owing a pass are included, which is what brings a library
            // left behind by an earlier version back into step.
            if !dryRun, let indexer {
                var owed = Set(changedIDs)
                if let pending = try? await store.pendingIndexCallIDs() { owed.formUnion(pending) }
                for callID in owed.sorted(by: { $0.rawValue.uuidString < $1.rawValue.uuidString }) {
                    do {
                        try await indexer.index(callID: callID, store: store)
                        // The indexing the pipeline was queued for has just happened here, so the
                        // queue must not keep counting it as pending work. Without this the pane
                        // listed the whole repaired library as still processing, and a second
                        // pass re-read every file for work that was already done.
                        try? await store.settleIndexedProcessingJob(callID: callID)
                        reindexed += 1
                    } catch {
                        // A call whose file has gone cannot be indexed, and that is a separate
                        // fault with its own repair. It is named in the report and the pass goes
                        // on, because one missing file must not stop the rest of the library.
                        failures.append("index \(callID.rawValue.uuidString): \(error)")
                    }
                }
            }
            writeRepairReport(
                summary: Self.glossaryRepairReport(
                    visited: callIDs.count,
                    changed: changedCalls,
                    failed: failedCalls,
                corrections: visitCount,
                    artifactsRemoved: artifactsRemoved,
                    glossaryLinesRemoved: glossaryLinesRemoved,
                    timestampsStripped: timestampsStripped,
                    foldedLines: foldedLines,
                    duplicatesRemoved: duplicatesRemoved,
                    ticketKeysRepaired: ticketRepairs,
                    reindexed: reindexed
                ),
                failures: failures,
                directory: backupDirectory
            )
            if changedCalls > 0 { await refreshMetadata() }
            return GlossaryRepairOutcome(
                callsVisited: callIDs.count,
                changedCalls: changedCalls,
                corrections: visitCount,
                failures: failedCalls,
                artifactsRemoved: artifactsRemoved,
                glossaryLinesRemoved: glossaryLinesRemoved,
                timestampsStripped: timestampsStripped,
                foldedLines: foldedLines,
                duplicatesRemoved: duplicatesRemoved,
                ticketRepairs: ticketRepairs,
                reindexed: reindexed
            )
        } catch {
            report(error, context: "Glossary Repair", category: .recovery)
            return nil
        }
    }

    /// Writes what a repair did beside the copies it made, and to the log.
    ///
    /// The command-line run has no window, and a repair that rewrites saved files should leave a
    /// record someone can read afterwards rather than a number that scrolled past.
    private func writeRepairReport(
        summary: String,
        failures: [String],
        directory: URL?
    ) {
        Logger(subsystem: "local.callrecorder.app", category: "recovery")
            .notice("transcript repair: \(summary, privacy: .public)")
        print("transcript repair: \(summary)")
        for failure in failures { print("  failed: \(failure)") }
        guard let directory else { return }
        let body = (["transcript repair", summary, ""] + failures.map { "failed: \($0)" })
            .joined(separator: "\n")
        try? Data(body.utf8).write(to: directory.appending(path: "repair-report.txt"))
    }

    /// One transcript with the glossary applied, and where the corrected files should go.
    private struct CorrectedTranscript {
        let record: TranscriptRecord
        let json: Data?
        let markdown: String?
        /// Spellings the glossary fixed, plus lines that were not speech.
        let replacements: Int
        let artifacts: TranscriptArtifacts.Outcome
        /// Words the pass removed because the recorder had written them down twice.
        let duplicatesRemoved: Int
        /// Whether the markdown lost the glossary line an earlier version wrote at the top.
        let glossaryLineRemoved: Bool
        /// Printed time ranges the pass took off the front of the markdown paragraphs.
        let timestampsStripped: Int
        /// Turns the pass joined into the paragraph above them, which is layout and not speech.
        let foldedLines: Int
        /// Ticket keys the pass wrote back onto numbers the decoder clipped or split in two.
        let ticketRepairs: Int
        /// Whether any of the three files would differ. The markdown can need a rewrite when the
        /// stored text does not: the two hold the same speech in different shapes, and the blank
        /// lines a removed segment leaves behind are a markdown fault.
        let changed: Bool
    }

    /// Applies the glossary and the not-speech rules to a transcript's saved text. Nothing is
    /// written here.
    ///
    /// The two run in one pass because they rewrite the same three places -- the stored text, the
    /// JSON the index is built from, and the markdown body -- and doing them apart would walk the
    /// library twice and back the same file up twice for one repair.
    private func correctedTranscript(
        _ record: TranscriptRecord,
        matcher: GlossaryCorrector.Matcher
    ) throws -> CorrectedTranscript {
        // The stored text is the join of the segments, so correcting it once gives the count of
        // spellings fixed in this transcript.
        let correctedText = matcher.correct(record.text)
        let textArtifacts = TranscriptArtifacts.filter(correctedText.text)
        // The speech the recorder wrote down twice, taken out of the stored text as well. The text,
        // the JSON and the markdown are the same words in three shapes, and a repair that cleaned
        // one of them would leave the other two saying it twice.
        let textDuplicates = TranscriptDeduplicator.deduplicate(text: textArtifacts.text)
        // A key the decoder clipped or split is put back, against the keys this same transcript
        // writes out in full. It runs on the text and on the segments below, because the saved file
        // is read as text and the index is built from the segments.
        let textTickets = TicketKeyRepair.repairing(textDuplicates.text)

        // The JSON carries the segment boundaries that the search index is built from, so it is
        // corrected too, and its result is what the indexer reads.
        var jsonData: Data?
        let jsonURL = URL(filePath: record.jsonPath)
        if let data = try? Data(contentsOf: jsonURL), !data.isEmpty {
            let decoder = JSONDecoder()
            if var document = try? decoder.decode(NormalizedTranscript.self, from: data) {
                let outcome = SpeechTranscript(language: document.language, segments: document.segments)
                    .applyingGlossary(matcher)
                let cleaned = TranscriptArtifacts.filter(segments: outcome.transcript.segments)
                let deduplicated = TranscriptDeduplicator.deduplicate(segments: cleaned.segments)
                let repaired = TicketKeyRepair.repairing(segments: deduplicated.segments)
                if outcome.corrections > 0 || cleaned.outcome.didChange || deduplicated.didChange
                    || repaired.repairs > 0 {
                    document = NormalizedTranscript(
                        callId: document.callId,
                        language: document.language,
                        model: document.model,
                        participants: document.participants,
                        glossary: document.glossary,
                        segments: repaired.segments
                    )
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    jsonData = try encoder.encode(document)
                }
            }
        }

        // Only the spoken body is corrected. The header names the people on the call, and a rule
        // that reached into it could rewrite a name out of the one line that lists them. The
        // glossary line an earlier version wrote is dropped here as well, so a file whose wording
        // needed no correction is still tidied when the pass runs over it.
        var correctedMarkdown: String?
        var markdownChanged = false
        var glossaryLineRemoved = false
        var timestampsStripped = 0
        var foldedLines = 0
        let markdownURL = URL(filePath: record.markdownPath)
        if let markdown = try? String(contentsOf: markdownURL, encoding: .utf8) {
            let withoutGlossary = TranscriptRenderer.removingGlossaryLine(from: markdown) ?? markdown
            glossaryLineRemoved = withoutGlossary != markdown
            let body = TranscriptRenderer.body(of: withoutGlossary)
            let outcome = matcher.correct(body)
            let cleaned = TranscriptArtifacts.filter(outcome.text)
            timestampsStripped = cleaned.strippedTimestamps
            let deduplicated = TranscriptDeduplicator.deduplicate(text: cleaned.text)
            let tickets = TicketKeyRepair.repairing(deduplicated.text)
            // Last, so a paragraph is built from lines that survived the rules above rather than
            // from lines that were about to be removed, and a folded paragraph is never rejoined
            // around a blank the cleaning was going to drop.
            let folded = TranscriptRenderer.foldingSpeakerTurns(tickets.text)
            foldedLines = folded.foldedLines
            let rebuilt = TranscriptRenderer.replacingBody(
                of: withoutGlossary,
                with: folded.text
            )
            if rebuilt != markdown {
                correctedMarkdown = rebuilt
                markdownChanged = true
            }
        }

        return CorrectedTranscript(
            record: TranscriptRecord(
                callID: record.callID,
                language: record.language,
                model: record.model,
                text: textTickets.text,
                markdownPath: record.markdownPath,
                jsonPath: record.jsonPath
            ),
            json: jsonData,
            markdown: correctedMarkdown,
            replacements: correctedText.replacementCount,
            artifacts: textArtifacts,
            duplicatesRemoved: textDuplicates.removedWords,
            glossaryLineRemoved: glossaryLineRemoved,
            timestampsStripped: timestampsStripped,
            foldedLines: foldedLines,
            ticketRepairs: textTickets.repairs,
            changed: correctedText.didChange
                || textArtifacts.didChange
                || textDuplicates.removedRuns > 0
                || textTickets.repairs > 0
                || markdownChanged
                || jsonData != nil
        )
    }

    /// Writes the corrected files beside the originals, which the caller has already backed up.
    private func writeCorrectedTranscript(
        _ corrected: CorrectedTranscript,
        record: TranscriptRecord
    ) throws {
        if let json = corrected.json {
            try json.write(to: URL(filePath: record.jsonPath), options: .atomic)
        }
        if let markdown = corrected.markdown {
            try Data(markdown.utf8).write(to: URL(filePath: record.markdownPath), options: .atomic)
        }
    }

    /// A dated folder for the pre-repair copies, created once per pass.
    private func makeGlossaryRepairBackupDirectory() throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let directory = applicationDirectory
            .appending(path: "Backups", directoryHint: .isDirectory)
            .appending(path: "Glossary repair \(stamp)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// Copies a transcript's files aside before they are rewritten.
    private func copyIntoBackup(
        _ record: TranscriptRecord,
        directory: URL,
        callID: CallID
    ) throws {
        let target = directory.appending(path: callID.rawValue.uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for path in [record.jsonPath, record.markdownPath] {
            let source = URL(filePath: path)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let destination = target.appending(path: source.lastPathComponent)
            if FileManager.default.fileExists(atPath: destination.path) { continue }
            try FileManager.default.copyItem(at: source, to: destination)
        }
        // The database text is not a file, so it is recorded so a hand repair can put it back.
        try Data(record.text.utf8).write(to: target.appending(path: "transcript-text.txt"))
    }

    func openBackupsFolder() {
        let directory = applicationDirectory.appending(path: "Backups", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(directory)
    }

    func restoreArtifact(_ item: RecoverableArtifact) async {
        do {
            try artifactRecovery.restore(item.callID)
            recoverableArtifacts = try artifactRecovery.items()
            recoveryMessage = "Working files restored."
            if
                item.kind == .discardedRecording,
                let store,
                let call = try await store.call(id: item.callID),
                recorderState.phase == .idle,
                let audioPath = call.audioPath,
                Self.audioIsOnDisk(call)
            {
                activeCallID = call.id
                finalizedAudioURL = URL(filePath: audioPath)
                activeSessionDirectory = item.originalDirectory
                apply(.restorePendingSession(sessionID: SessionID(rawValue: call.id.rawValue)))
                await captureQueue.enqueue { [weak self] in
                    await self?.queueCurrentCall()
                }
            }
        } catch {
            report(error, context: "Restore Working Files", category: .recovery)
        }
    }

    func purgeArtifact(_ item: RecoverableArtifact) async {
        do {
            try artifactRecovery.purge(item.callID)
            recoverableArtifacts = try artifactRecovery.items()
            if item.kind == .discardedRecording, let store {
                try await store.deleteCall(item.callID)
            }
            recoveryMessage = "Working files permanently deleted."
        } catch {
            report(error, context: "Delete Working Files", category: .recovery)
        }
    }

    func openRecordingsFolder() {
        let url = URL(filePath: settings.outputDirectory, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func apply(_ event: RecorderEvent) {
        let previousPhase = recorderState.phase
        recorderState = RecorderReducer.reduce(state: recorderState, event: event)
        updateMenuBarBlink()
        // A call that comes back while the previous recording is still being saved is the next
        // recording, not a state the recorder should miss because the phase was busy then.
        if previousPhase != .idle, recorderState.phase == .idle {
            startAutomaticRecordingIfPossible()
        }
    }

    /// Tells the icon whether this moment is one a blink describes.
    ///
    /// Called from the one place the recorder's phase changes, so the blink starts with a
    /// recording and stops with it, whatever stopped it.
    private func updateMenuBarBlink() {
        menuBarBlinker.onDim = { [weak self] dimmed in self?.menuBarIconDimmed = dimmed }
        menuBarBlinker.update(
            shouldBlink: MenuBarView.statusItemBlinks(
                phase: recorderState.phase,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
        )
    }

    /// Moves the recorder into a state for a layout render, and only for a layout render.
    ///
    /// The popover looks different in every phase, and the phases that matter most are the ones
    /// that are hard to reach on demand: a failed save, a call waiting for participants, a
    /// transcription in flight. The states are produced by the same reducer that drives a real
    /// recording, so a render shows the layout the app produces rather than one assembled for the
    /// picture. Outside preview mode this does nothing, which keeps a real recorder unreachable
    /// from it.
    func enterPreviewRecorderState(_ preview: PreviewRecorderState) {
        guard Self.isPreviewMode else { return }
        // Each state starts from idle. The reducer ignores an event that does not apply to the
        // current phase, so without this reset a state would silently render as the previous one.
        recorderState = .idle
        errorMessage = nil
        errorDetails = nil
        for event in preview.events {
            apply(event)
        }
        recordedSecondsBeforePause = 0
        recordingPausedAt = nil
        if preview.showsElapsedTime {
            // A paused call has already banked what it recorded, so the picture shows the clock the
            // way a paused call reaches it: a finished number and a stopped run.
            if recorderState.phase == .paused {
                recordedSecondsBeforePause = 754
                recordingPausedAt = Date()
                recordingStartedAt = nil
            } else {
                recordingStartedAt = Date().addingTimeInterval(-754)
            }
        } else {
            recordingStartedAt = nil
        }
        if let message = preview.failureMessage {
            errorMessage = message
            errorDetails = "ArtefactError: the working files for this call are no longer on disk.\n"
                + "Recorded at 10:41, last stage: finalizing artefacts."
        }
    }


    private func microphoneActivityChanged(_ isActive: Bool) {
        cancelAutomaticStopGrace()
        automaticStartTask?.cancel()
        if
            isActive,
            settings.automaticDetectionEnabled,
            recorderState.phase == .idle
        {
            startAutomaticRecordingIfPossible()
            return
        }
        apply(.externalMicrophoneChanged(isActive: isActive, newSessionID: nil))
        scheduleAutomaticStopIfNeeded()
    }

    /// Waits out the confirmation window before a recording starts by itself.
    ///
    /// A call is two-way and it lasts. A voice message, a voice search, and a dictation session
    /// take the microphone and play nothing, and a microphone that is busy for a moment is not a
    /// meeting: starting on the microphone alone is what made recordings with one side and no
    /// speech in them.
    private func startAutomaticRecordingIfPossible() {
        automaticStartTask?.cancel()
        guard
            settings.automaticDetectionEnabled,
            recorderState.phase == .idle,
            !recorderState.automaticStartSuppressed,
            activityMonitor.externalMicrophoneActive,
            activityMonitor.twoWayCallActive
        else { return }
        automaticStartTask = Task { [weak self] in
            let window = AutomaticRecordingRails.confirmationSeconds
            try? await Task.sleep(for: .seconds(window))
            guard !Task.isCancelled, let self else { return }
            let who = self.activityMonitor.microphoneHolderBundleID ?? "an unknown app"
            guard
                self.activityMonitor.externalMicrophoneActive,
                self.activityMonitor.twoWayCallActive
            else {
                Self.automaticLogger.notice(
                    "not starting: \(who, privacy: .public) stopped holding the microphone or playing the other side"
                )
                return
            }
            guard self.settings.automaticDetectionEnabled, self.recorderState.phase == .idle else {
                return
            }
            Self.automaticLogger.notice(
                "starting by itself: \(who, privacy: .public) held the microphone and played the other side for \(Int(window), privacy: .public) seconds"
            )
            self.captureQueue.enqueue { [weak self] in
                await self?.beginRecording(automatic: true)
            }
        }
    }

    /// The other side of the call stopped playing.
    ///
    /// Discord can keep its input stream open after leaving a voice channel, so the microphone
    /// answer never changes. It does stop playing the call, and that is the same end of the call
    /// seen from the other side.
    private func callActivityChanged(_ isActive: Bool) {
        cancelAutomaticStopGrace()
        automaticStartTask?.cancel()
        if isActive, settings.automaticDetectionEnabled, recorderState.phase == .idle {
            startAutomaticRecordingIfPossible()
            return
        }
        scheduleAutomaticStopIfNeeded()
    }

    /// Stops an automatic recording once either side of the call has gone.
    ///
    /// A call is over when its app stops playing the other side or stops holding the microphone.
    /// The grace is the same one the microphone release has always used, and the answer is read
    /// again when it ends and again when the queued stop runs, because a device that comes back
    /// during either is a call still going.
    private func scheduleAutomaticStopIfNeeded() {
        cancelAutomaticStopGrace()
        guard
            recorderState.phase == .recording,
            !recorderState.automaticStartSuppressed,
            let sessionID = recorderState.sessionID
        else { return }
        guard
            !activityMonitor.externalMicrophoneActive
                || !activityMonitor.twoWayCallActive
        else { return }
        let delay = settings.automaticStopGraceSeconds
        let request = AutomaticStopRequest(
            sessionID: sessionID,
            generation: stopGraceGeneration
        )
        stopGraceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            guard self.automaticStopIsCurrent(request) else { return }
            self.captureQueue.enqueue { [weak self] in
                guard let self, self.automaticStopIsCurrent(request) else { return }
                await self.stopRecording(.callEnded)
            }
        }
    }

    private func cancelAutomaticStopGrace() {
        stopGraceTask?.cancel()
        stopGraceTask = nil
        stopGraceGeneration &+= 1
    }

    private func automaticStopIsCurrent(_ request: AutomaticStopRequest) -> Bool {
        Self.automaticStopIsCurrent(
            request,
            generation: stopGraceGeneration,
            state: recorderState,
            externalMicrophoneActive: activityMonitor.externalMicrophoneActive,
            twoWayCallActive: activityMonitor.twoWayCallActive
        )
    }

    nonisolated static func automaticStopIsCurrent(
        _ request: AutomaticStopRequest,
        generation: Int,
        state: RecordingState,
        externalMicrophoneActive: Bool,
        twoWayCallActive: Bool
    ) -> Bool {
        generation == request.generation
            && state.sessionID == request.sessionID
            && state.phase == .recording
            && !state.automaticStartSuppressed
            && (!externalMicrophoneActive || !twoWayCallActive)
    }

    /// Stops a recording that has run past the ceiling.
    ///
    /// A call app usually releases the microphone when the meeting ends, and the recorder that
    /// watches the microphone then stops by itself. This is the backstop for the times it does not.
    /// A microphone left open records the room, and the library has fifteen hours of exactly that,
    /// in three recordings nobody asked for. The check is on the recorded time rather than on the
    /// clock, so a call paused for an hour is judged by what it holds.
    ///
    /// Only a recording this app started by itself is stopped, and only while the setting is on.
    /// The control that a person presses is not overruled by a timer.
    private func startRecordingLimits() {
        recordingLimitTask?.cancel()
        guard
            settings.maximumAutomaticRecordingMinutes > 0 || settings.silenceStopMinutes > 0
        else {
            recordingLimitTask = nil
            return
        }
        recordingLimitTask = Task { [weak self] in
            // Fifteen seconds is short enough that a long recording is not much past its limit, and
            // long enough that the check costs nothing while a call runs.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { return }
                guard self.recorderState.phase == .recording else { continue }

                let ceiling = self.settings.maximumAutomaticRecordingMinutes
                let silence = self.settings.silenceStopMinutes
                let recorded = Self.recordedSeconds(
                    banked: self.recordedSecondsBeforePause,
                    currentRunStartedAt: self.recordingStartedAt,
                    paused: self.recordingPausedAt != nil,
                    at: Date()
                )
                if AutomaticRecordingRails.hasReachedCeiling(
                    recordedSeconds: recorded,
                    maximumMinutes: ceiling
                ) {
                    Logger(subsystem: "local.callrecorder.app", category: "capture")
                        .notice(
                            "stopping an automatic recording at its \(Int(ceiling), privacy: .public) minute ceiling"
                        )
                    self.errorMessage = "Stopped after " + String(Int(ceiling))
                        + " minutes. A call app held the microphone longer than the limit allows."
                    self.stopForLimit()
                    return
                }

                // The quiet rail. Its evidence is a measurement: the meter reports nothing until it
                // has read a buffer, and a rail that cannot measure does nothing rather than stop a
                // call it cannot hear.
                if silence > 0,
                   let silent = self.captureSession.levels.silentSeconds(),
                   AutomaticRecordingRails.hasBeenSilent(
                       silentFor: silent,
                       maximumMinutes: silence
                   )
                {
                    Logger(subsystem: "local.callrecorder.app", category: "capture")
                        .notice(
                            "stopping an automatic recording after \(Int(silent), privacy: .public) silent seconds"
                        )
                    self.errorMessage = "Stopped after " + String(Int(silence))
                        + " minutes without speech. The call had ended and its app still held the microphone."
                    self.stopForLimit()
                    return
                }
            }
        }
    }

    /// Asks for the stop both limits use, on the queue that owns capture work.
    private func stopForLimit() {
        _ = captureQueue.enqueue { [weak self] in
            await self?.stopRecording(.rail)
        }
    }

    private func beginRecording(automatic: Bool) async {
        guard recorderState.phase == .idle, !captureOperationInFlight else { return }
        // Taken before the first wait and held to the end: a start waits on the microphone check and
        // on the grant, and a second start arriving during either wait must find the recorder busy
        // rather than start a second capture of the same device.
        captureOperationInFlight = true
        defer { captureOperationInFlight = false }
        // A check holds the audio input open. The recorder is about to want the same device, and
        // the row that offers the check says the recording's own level once it has it. The stop is
        // waited for rather than asked for: the capture is refused while one is already running.
        await microphoneCheck.stop()
        // The microphone is asked for where it is used, on a copy of the app that has never asked.
        // Without the grant the recording starts anyway and holds the other side alone, which is
        // the one failure nobody can hear: the file plays and the transcript is written, and the
        // person's own words are simply not in either.
        if !audioDevices.microphones.isEmpty, !microphoneGranted {
            await requestMicrophoneAccess()
        }
        guard let pipeline else {
            errorMessage = "ffmpeg and ffprobe are required to save recordings."
            apply(.fail(.storageUnavailable))
            return
        }
        let startedAt = Date()
        let sessionID = SessionID(rawValue: UUID())
        let callID = CallID(rawValue: sessionID.rawValue)
        let dirName = CallRecorderFolderNameFormatter.string(from: startedAt)
        let directory = URL(filePath: settings.outputDirectory, directoryHint: .isDirectory)
            .appending(path: dirName, directoryHint: .isDirectory)
        do {
            _ = try await captureSession.startSegment(
                directory: directory,
                index: 1,
                microphoneDeviceID: settings.selectedMicrophoneID,
                allowsMissingMicrophone: settings.recordsWithoutMicrophone
            )
            if automatic, !activityMonitor.externalMicrophoneActive {
                _ = try await captureSession.finishSegment()
                return
            }
            try await pipeline.start(callID: callID, startedAt: startedAt)
            activeSessionDirectory = directory
            activeCallID = callID
            finalizedAudioURL = nil
            capturedSegments = []
            nextSegmentIndex = 2
            recordingStartedAt = startedAt
            // A recording this app started by itself carries a ceiling, so a call app that holds
            // the microphone open after the meeting ends cannot record a room for hours.
            if automatic { startRecordingLimits() }
            // A Mac that sleeps during a call is a recording that stops in the middle of one.
            startRecordingActivity()
            // A new call starts its own count, so nothing banked by the call before it is added on.
            recordedSecondsBeforePause = 0
            if automatic {
                apply(.externalMicrophoneChanged(isActive: true, newSessionID: sessionID))
                scheduleAutomaticStopIfNeeded()
            } else {
                apply(
                    .externalMicrophoneChanged(
                        isActive: activityMonitor.externalMicrophoneActive,
                        newSessionID: nil
                    )
                )
                apply(.manualStart(sessionID: sessionID))
            }
            // Every call starts with screenshots off unless the person has explicitly asked for
            // them to start by themselves. The quick switch in the popover turns them on for the
            // call that is running.
            screenshotsActiveForCurrentCall = settings.screenshotsEnabled
            syncScreenshotCapture()
        } catch {
            if AudioCaptureSession.isScreenRecordingPermissionDeniedError(error) {
                // The permission is a fact about the app rather than a capture that went wrong. The
                // card above the recent list carries the instructions and the button, so this line
                // names the permission, and the frame is left idle: there is nothing to stop, and
                // a start after the grant is a fresh attempt.
                screenRecordingGranted = false
                report(error, context: "Capture Start", category: .capture)
                // After the report, which writes the redacted error into the same line.
                errorMessage = ScreenRecordingPermission.refusal
                return
            }
            report(error, context: "Capture Start", category: .capture)
            if error is AudioCaptureError {
                // Capture errors are written to diagnostics above, but the visible message needs
                // the recovery instruction rather than the reflected enum case name.
                errorMessage = error.localizedDescription
            }
            apply(.fail(.captureUnavailable))
        }
    }

    /// Keeps this app out of App Nap for as long as it is running.
    ///
    /// A menu bar app that is doing nothing looks exactly like a menu bar app that has been
    /// suspended, and macOS suspends the quiet one: timers drift, a local server answers seconds
    /// late, and work is finished after the moment it was for. Amanu's notes call this out first,
    /// because every symptom of it points at the wrong thing.
    private func startApplicationActivity() {
        guard applicationActivity == nil, !Self.isPreviewMode else { return }
        applicationActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: "Call Recorder watches for calls and answers its own windows"
        )
    }

    /// Keeps the machine awake while a call is being recorded.
    private func startRecordingActivity() {
        guard recordingActivity == nil else { return }
        recordingActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Call Recorder is recording a call"
        )
    }

    private func finishRecordingActivity() {
        guard let recordingActivity else { return }
        ProcessInfo.processInfo.endActivity(recordingActivity)
        self.recordingActivity = nil
    }

    /// Runs the screen-photograph timer while this call is being recorded and the switch is on.
    ///
    /// The photographs sit on the same clock as the transcript. Pausing ends the timer, and
    /// resuming starts it at the banked number of seconds, so time spent paused is not drawn as a
    /// stretch of the call with no pictures.
    private func syncScreenshotCapture() {
        guard
            ScreenshotCaptureEligibility.shouldStart(
                enabled: screenshotsActiveForCurrentCall,
                recording: recorderState.phase == .recording,
                permissionGranted: screenRecordingGranted,
                hasDirectory: activeSessionDirectory != nil,
                transitioning: screenshotCaptureTransitioning
            ),
            let directory = activeSessionDirectory
        else {
            screenshotCapture.stop()
            return
        }
        let offset = Self.recordedSeconds(
            banked: recordedSecondsBeforePause,
            currentRunStartedAt: recordingStartedAt,
            paused: false,
            at: Date()
        )
        screenshotCapture.start(
            callDirectory: directory,
            interval: settings.screenshotInterval,
            resolution: settings.screenshotResolution,
            offsetMs: max(0, Int(offset * 1_000))
        )
    }

    /// Adds the seconds recorded since the last start to the bank, and stops the live count.
    ///
    /// Called from the one place that ends a run of the recorder. It is written as a function of the
    /// dates rather than of a clock reading so a test can ask what it does at a chosen moment.
    private func bankRecordedSeconds(at now: Date = Date()) {
        guard let started = recordingStartedAt else { return }
        recordedSecondsBeforePause += max(0, now.timeIntervalSince(started))
        recordingStartedAt = nil
    }

    /// How much of this call has been recorded, in seconds, at a given moment.
    ///
    /// A paused call returns what was banked and does not grow, which is the whole point: no audio
    /// is captured while paused, so the number a person reads has to agree with the recording.
    nonisolated static func recordedSeconds(
        banked: TimeInterval,
        currentRunStartedAt: Date?,
        paused: Bool,
        at now: Date
    ) -> TimeInterval {
        guard !paused, let started = currentRunStartedAt else { return max(0, banked) }
        return max(0, banked) + max(0, now.timeIntervalSince(started))
    }

    private func pauseRecording() async {
        guard recorderState.phase == .recording, !captureOperationInFlight else { return }
        captureOperationInFlight = true
        screenshotCaptureTransitioning = true
        defer {
            captureOperationInFlight = false
            screenshotCaptureTransitioning = false
        }
        screenshotCapture.cancel()
        do {
            capturedSegments.append(try await captureSession.finishSegment())
            // Banked before the phase changes, so the seconds between here and the resume belong to
            // the pause and not to the recording.
            bankRecordedSeconds()
            recordingPausedAt = Date()
            apply(.manualPause)
            await screenshotCapture.waitForStop()
        } catch {
            screenshotCapture.stop()
            errorMessage = error.localizedDescription
            apply(.fail(.captureUnavailable))
        }
    }

    private func resumeRecording() async {
        guard
            recorderState.phase == .paused,
            !captureOperationInFlight,
            let activeSessionDirectory
        else { return }
        captureOperationInFlight = true
        defer { captureOperationInFlight = false }
        do {
            _ = try await captureSession.startSegment(
                directory: activeSessionDirectory,
                index: nextSegmentIndex,
                microphoneDeviceID: settings.selectedMicrophoneID,
                allowsMissingMicrophone: settings.recordsWithoutMicrophone
            )
            nextSegmentIndex += 1
            // The next run starts counting from now rather than from the start of the call.
            recordingStartedAt = Date()
            recordingPausedAt = nil
            apply(.manualResume)
            syncScreenshotCapture()
        } catch {
            if AudioCaptureSession.isScreenRecordingPermissionDeniedError(error) {
                // The recording stays paused and keeps the audio it holds. Ending it here would
                // throw away a call the person can still choose to keep.
                screenRecordingGranted = false
                report(error, context: "Capture Resume", category: .capture)
                // After the report, which writes the redacted error into the same line.
                errorMessage = ScreenRecordingPermission.refusal
                return
            }
            errorMessage = error.localizedDescription
            apply(.fail(.captureUnavailable))
        }
    }

    /// The reason a stop was asked for, which is the event the reducer is given.
    ///
    /// A person's stop and a rail's stop are not the same request. The microphone-release grace
    /// is the answer to a caller letting the microphone go, and the reducer refuses it while the
    /// microphone is still held -- correctly, because a microphone that came back must not end
    /// the recording. The rails stop for their own reasons, and the call's app is usually still
    /// holding the microphone when they fire.
    private enum StopReason {
        /// Stop pressed, or the discard confirmed.
        case person
        /// The calling app released the microphone and the grace has run out.
        case microphoneReleased
        /// The calling app stopped playing the other side while it still held the microphone.
        case callEnded
        /// The ceiling, or ten minutes of silence.
        case rail
    }

    /// Stops the capture that is running and settles what it holds.
    ///
    /// The discarding flag is the person's answer to the confirm's Discard: the capture is
    /// stopped the same way Stop stops it, and the audio it holds is given up instead of being
    /// finalized and queued. The stopping work is the same either way, so it is the same path.
    private func stopRecording(_ reason: StopReason, discarding: Bool = false) async {
        guard recorderState.phase == .recording || recorderState.phase == .paused else { return }
        guard !captureOperationInFlight else { return }
        cancelAutomaticStopGrace()
        recordingLimitTask?.cancel()
        recordingLimitTask = nil
        screenshotsActiveForCurrentCall = false
        captureOperationInFlight = true
        screenshotCaptureTransitioning = true
        defer {
            captureOperationInFlight = false
            screenshotCaptureTransitioning = false
        }
        defer { finishRecordingActivity() }
        // Stop new photographs before the audio, so a stuck screen request cannot extend the call.
        // An encode already underway gets the bounded wait after the audio segment is closed.
        screenshotCapture.cancel()
        switch reason {
        case .person: apply(.manualStop)
        case .microphoneReleased: apply(.automaticStopGraceElapsed)
        case .callEnded: apply(.externalCallEnded)
        case .rail: apply(.limitStop)
        }
        let automatic = reason != .person
        do {
            if recorderState.phase == .finalizing, !capturedSegments.contains(where: {
                $0.index == nextSegmentIndex - 1
            }) {
                do {
                    capturedSegments.append(try await captureSession.finishSegment())
                } catch AudioCaptureError.notCapturing where !capturedSegments.isEmpty {}
            }
            guard
                let activeCallID,
                let activeSessionDirectory
            else { throw AudioCaptureError.notCapturing }
            let endedAt = Date()
            // A recording this app started by itself, and that lasted less than the floor, is a
            // microphone that opened for a moment and not a call. It goes where a recording
            // discarded by hand goes, and nothing is ever transcribed from it.
            let recorded = Self.recordedSeconds(
                banked: recordedSecondsBeforePause,
                currentRunStartedAt: recordingStartedAt,
                paused: false,
                at: endedAt
            )
            await screenshotCapture.waitForStop()
            let minimum = settings.minimumAutomaticRecordingSeconds
            // A recording the person gave up and a recording the app started by itself and found
            // too short go to the same place for the same reason: neither is kept, and both are
            // held in Recently Deleted for a day rather than deleted outright.
            let tooShortToKeep =
                automatic
                && AutomaticRecordingRails.isTooShort(
                    recordedSeconds: recorded,
                    minimumSeconds: minimum
                )
            if discarding || tooShortToKeep {
                guard let store else { throw AudioCaptureError.notCapturing }
                _ = try await RecordingDisposal(recovery: artifactRecovery, store: store).discard(
                    activeCallID,
                    sourceDirectory: activeSessionDirectory
                )
                clearRecordingContext()
                apply(.audioFinalizedAndQueued)
                recoverableArtifacts = (try? artifactRecovery.items()) ?? recoverableArtifacts
                if discarding {
                    recoveryMessage = "Recording moved to Recently Deleted for 24 hours."
                    Logger(subsystem: "local.callrecorder.app", category: "capture")
                        .notice(
                            "discarded a recording of \(Int(recorded.rounded()), privacy: .public) seconds at the person's request"
                        )
                } else {
                    recoveryMessage = "A recording of " + String(Int(recorded.rounded()))
                        + " s was shorter than the " + String(Int(minimum))
                        + " s minimum, so it was discarded."
                    Logger(subsystem: "local.callrecorder.app", category: "capture")
                        .notice(
                            "discarded an automatic recording of \(Int(recorded.rounded()), privacy: .public) seconds"
                        )
                }
                return
            }
            let snapshot = PendingBackgroundCall(
                callID: activeCallID,
                segments: capturedSegments.map {
                    SegmentSnapshot(
                        index: $0.index,
                        systemURL: $0.system?.fileURL,
                        microphoneURL: $0.microphone?.fileURL,
                        // The place each side sits on the recording's clock is carried to the
                        // finalizer: a side that was captured in more than one piece is laid on
                        // that timeline, and a side captured in one piece is copied. Both answers
                        // need the numbers, and the finalizer is in another process by then.
                        systemStartSeconds: $0.system?.firstPresentationSeconds,
                        systemDurationSeconds: $0.system?.durationSeconds,
                        microphoneStartSeconds: $0.microphone?.firstPresentationSeconds,
                        microphoneDurationSeconds: $0.microphone?.durationSeconds
                    )
                },
                destination: activeSessionDirectory,
                endedAt: endedAt,
                keepsAudio: !settings.removeAudioAfterTranscription
            )
            self.activeCallID = nil
            finalizedAudioURL = nil
            self.activeSessionDirectory = nil
            capturedSegments = []
            nextSegmentIndex = 1
            selectedParticipantIDs.removeAll()
            recordingStartedAt = nil
            recordedSecondsBeforePause = 0
            await backgroundFinalization.enqueue(snapshot)
            apply(.audioFinalizedAndQueued)
        } catch {
            screenshotCapture.stop()
            errorMessage = error.localizedDescription
            apply(.fail(.storageUnavailable))
        }
    }

    private func queueCurrentCall() async {
        guard recorderState.phase == .awaitingParticipants else { return }
        guard let store, let activeCallID else {
            errorMessage = "The finalized call could not be queued."
            apply(.fail(.transcriptionFailed))
            return
        }
        errorMessage = nil
        do {
            try await store.setParticipants(Array(selectedParticipantIDs), for: activeCallID)
            self.activeCallID = nil
            finalizedAudioURL = nil
            activeSessionDirectory = nil
            capturedSegments = []
            nextSegmentIndex = 1
            selectedParticipantIDs.removeAll()
            apply(.processingQueued)
            try await refreshMetadata(from: store)
            await processor?.processNext()
        } catch {
            report(error, context: "Queue Processing")
            apply(.fail(.transcriptionFailed))
        }
    }

    private func discardCurrentCall() async {
        guard RecordingDiscard.intent(for: recorderState.phase) == .discardHeld else { return }
        guard
            let store,
            let callID = activeCallID,
            let source = activeSessionDirectory
                ?? finalizedAudioURL?.deletingLastPathComponent()
        else {
            report(ArtifactRecoveryError.sourceUnavailable, context: "Discard Recording")
            return
        }
        do {
            _ = try await RecordingDisposal(recovery: artifactRecovery, store: store).discard(
                callID,
                sourceDirectory: source
            )
            clearRecordingContext()
            apply(.discard)
            recoverableArtifacts = try artifactRecovery.items()
            recoveryMessage = "Recording moved to Recently Deleted for 24 hours."
        } catch {
            report(error, context: "Discard Recording", category: .recovery)
        }
    }

    private func purgeExpiredArtifacts(store: CallStore) async throws {
        for item in try artifactRecovery.items() where item.purgeAfter <= Date() {
            try artifactRecovery.purge(item.callID)
            if item.kind == .discardedRecording {
                try await store.deleteCall(item.callID)
            }
        }
    }

    /// Runs one stage, and names the call whose work can be stopped while it runs.
    ///
    /// The flag below is what the process layer polls, and the call it belongs to is what the
    /// row's Stop control reaches. Only the stages that hand work to another process are named:
    /// the ones that move rows in the database finish in a moment, and a stop that did nothing
    /// would be worse than no control at all.
    private func runProcessingStage(_ job: ProcessingJob) async throws -> ProcessingStage {
        let cancellation = ProcessCancellation()
        stageCancellation = cancellation
        if job.stage.canBeStopped { stoppableCallID = job.callID }
        defer {
            if stoppableCallID == job.callID { stoppableCallID = nil }
            stageCancellation = nil
        }
        return try await performProcessingStage(job, cancellation: cancellation)
    }

    /// Cuts the short clips the speaker review plays, without the room tone around the words.
    ///
    /// A diarized turn can open with seconds of silence, and a review card is where a person
    /// decides who a voice is. The clip is cut once and kept, so pressing play again is instant.
    @ObservationIgnored private lazy var speakerSamples: SpeakerSampleBuilder? = {
        guard let finalizer = pipeline?.finalizer else { return nil }
        return SpeakerSampleBuilder(
            ffmpeg: finalizer.ffmpeg,
            ffprobe: finalizer.ffprobe,
            directory: applicationDirectory.appending(
                path: "Speaker Samples",
                directoryHint: .isDirectory
            )
        )
    }()

    /// The clip for one review excerpt: the words, with the silence around them removed.
    ///
    /// A clip that cannot be cut is not something to read as a failure, so this answers nil and
    /// the caller plays the recording itself instead.
    func speakerSample(
        callID: CallID,
        startMilliseconds: Int,
        endMilliseconds: Int,
        audio: URL
    ) async -> URL? {
        guard let speakerSamples else { return nil }
        return try? await speakerSamples.sample(
            callID: callID,
            startMilliseconds: startMilliseconds,
            endMilliseconds: endMilliseconds,
            audio: audio
        )
    }

    // MARK: - The transcription model

    /// Whether the model and everything that runs it are in place.
    var transcriptionModelIsReady: Bool {
        speechRuntime.state.isReady && qwenModelIsInstalled
    }

    /// The model this app records with, as the Speech card names it.
    var transcriptionModel: SupportingModel? {
        supportingManager.models.first { $0.id == SupportingModel.qwen3ASRID }
    }

    /// Whether the model's files are on disk and verified.
    var qwenModelIsInstalled: Bool {
        guard let model = transcriptionModel else { return false }
        return supportingManager.state(for: model).isInstalled
    }

    /// Fetches the model. The row shows the download's own progress.
    func downloadTranscriptionModel() {
        guard let model = transcriptionModel else { return }
        speechRuntime.refresh()
        supportingManager.download(model)
    }

    /// Gives the space back. Nothing transcribes until the model is fetched again.
    func deleteTranscriptionModel() {
        guard let model = transcriptionModel else { return }
        try? supportingManager.delete(model)
    }

    // MARK: - The speech reader

    /// Reads the remote token once, when the pane opens or a remote reading needs it.
    ///
    /// Reading it at launch would ask the Keychain for an item on every start, including the starts
    /// that read every call on this Mac. The read is also what gives a rebuilt copy of the app a
    /// chance to report why macOS would not hand the item over rather than silently reading no
    /// token.
    func loadSpeechEndpointTokenIfNeeded() {
        guard !speechEndpointTokenLoaded else { return }
        speechEndpointTokenLoaded = true
        do {
            speechEndpointToken = try SpeechEndpointTokenStore().readToken() ?? ""
            speechEndpointTokenError = nil
        } catch {
            speechEndpointToken = ""
            speechEndpointTokenError = error.localizedDescription
        }
    }

    /// Keeps the typed token in the Keychain.
    func saveSpeechEndpointToken() {
        do {
            try SpeechEndpointTokenStore().writeToken(speechEndpointToken)
            speechEndpointToken = speechEndpointToken.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            speechEndpointTokenError = nil
            speechEndpointTest = .success(
                speechEndpointToken.isEmpty
                    ? "The stored token was removed. This endpoint is asked without one."
                    : "The token is stored in the login Keychain."
            )
        } catch {
            speechEndpointTokenError = error.localizedDescription
            speechEndpointTest = .failure(error.localizedDescription)
        }
    }

    /// Removes the token from the Keychain and from the field.
    func clearSpeechEndpointToken() {
        do {
            try SpeechEndpointTokenStore().deleteToken()
            speechEndpointToken = ""
            speechEndpointTokenError = nil
            speechEndpointTest = .success(
                "The token was removed from the login Keychain."
            )
        } catch {
            speechEndpointTokenError = error.localizedDescription
            speechEndpointTest = .failure(error.localizedDescription)
        }
    }

    /// Posts one second of silence and reports what the endpoint answered.
    ///
    /// The check uses the address, model, token, and timeout in the fields rather than the saved
    /// settings, so a person can prove a change before choosing the remote reader.
    func testSpeechEndpoint() {
        guard !speechEndpointTest.isTesting else { return }
        let address = settings.remoteSpeechURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else {
            speechEndpointTest = .failure("Enter an endpoint first.")
            return
        }
        loadSpeechEndpointTokenIfNeeded()
        let configuration = RemoteSpeechConfiguration(
            baseURL: address,
            model: settings.remoteSpeechModel,
            token: speechEndpointToken,
            timeoutSeconds: settings.remoteSpeechTimeoutSeconds
        )
        let reader = RemoteSpeechReader(
            configuration: configuration,
            ffmpeg: ToolLocator.standard.locate("ffmpeg")
        )
        speechEndpointTest = .testing
        Task {
            do {
                let report = try await reader.connectionReport()
                speechEndpointTest = .success("Connected. The endpoint answered " + report.summary)
            } catch {
                speechEndpointTest = .failure(error.localizedDescription)
            }
        }
    }

    /// The remote reader's settings, when there is an address to send to.
    ///
    /// Nil means the choice is local, or the remote address is blank. Both cases read with the
    /// local model: an endpoint that was never named is not a failure to fall back from.
    private var remoteSpeechConfiguration: RemoteSpeechConfiguration? {
        guard settings.speechReader == .remote else { return nil }
        let address = settings.remoteSpeechURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return nil }
        loadSpeechEndpointTokenIfNeeded()
        return RemoteSpeechConfiguration(
            baseURL: address,
            model: settings.remoteSpeechModel,
            token: speechEndpointToken,
            timeoutSeconds: settings.remoteSpeechTimeoutSeconds
        )
    }

    /// Whether a call can be read with the reader that was chosen.
    ///
    /// A configured endpoint is enough to start: the local model is checked by the fallback
    /// itself, and a Mac that has never installed the model can still read calls remotely.
    private var speechReaderIsAvailable: Bool {
        if remoteSpeechConfiguration != nil { return true }
        return speechRuntime.state.isReady && qwenModelIsInstalled
    }

    /// The reader for this call: local alone, or the endpoint with the local model behind it.
    private func makeSpeechReader() -> any SpeechReading {
        guard let configuration = remoteSpeechConfiguration else { return qwenEngine }
        return FallbackSpeechReader(
            remote: RemoteSpeechReader(
                configuration: configuration,
                ffmpeg: ToolLocator.standard.locate("ffmpeg")
            ),
            local: qwenEngine
        )
    }

    private func performProcessingStage(
        _ job: ProcessingJob,
        cancellation: ProcessCancellation
    ) async throws -> ProcessingStage {
        guard let store, let pipeline else { throw BackgroundProcessingError.pipelineUnavailable }
        switch job.stage {
        case .awaitingParticipants, .ready:
            throw BackgroundProcessingError.unexpectedStage(job.stage)
        case .queued:
            return .transcribing
        case .transcribing:
            guard
                let call = try await store.call(id: job.callID),
                let audioPath = call.audioPath,
                Self.audioIsOnDisk(call)
            else { throw BackgroundProcessingError.audioUnavailable }
            // The runtime and the model are checked before the call is claimed, so a Mac that is
            // missing either is told what to fetch instead of holding a call that cannot finish.
            guard speechReaderIsAvailable else {
                throw BackgroundProcessingError.modelUnavailable
            }
            let participants = try await store.participants(for: job.callID)
            let glossary = try await store.listGlossaryTerms()
            let audio = URL(filePath: audioPath)
            _ = try await pipeline.transcribe(
                callID: job.callID,
                audio: audio,
                modelID: Self.transcriptionModelName,
                participantIDs: participants.map(\.id),
                localParticipantID: settings.localParticipantID,
                glossary: glossary,
                directory: audio.deletingLastPathComponent(),
                queueIndexing: false,
                using: Transcriber(
                    language: settings.transcriptionLanguage,
                    includeTimestamps: settings.transcriptTimestamps,
                    cancellation: cancellation,
                    engine: makeSpeechReader()
                )
            )
            return .diarizing
        case .diarizing:
            guard let call = try await store.call(id: job.callID), let audioPath = call.audioPath else {
                throw BackgroundProcessingError.audioUnavailable
            }
            try await pipeline.recognizeSpeakers(
                callID: job.callID,
                audioDirectory: URL(filePath: audioPath).deletingLastPathComponent(),
                using: diarizer, speakerStore: speakerStore,
                revisionManager: transcriptRevisionManager,
                localParticipantID: settings.localParticipantID,
                usesParticipantCount: settings.diarizationUsesParticipantCount,
                speakerCountOverride: speakerCountOverrides[job.callID],
                timestamps: settings.transcriptTimestamps,
                cancellation: cancellation
            )
            return .attributing
        case .attributing:
            return .indexing
        case .indexing:
            guard let indexer else { throw BackgroundProcessingError.indexerUnavailable }
            try await indexer.index(
                callID: job.callID,
                store: store,
                cancellation: cancellation
            )
            return .finalizingArtifacts
        case .finalizingArtifacts:
            try await promoteTranscript(for: job.callID, store: store)
            await writePlayableMixWhenAudioIsKept(job.callID, store: store)
            do {
                _ = try await artifactRecovery.finalizeReadyCall(
                    job.callID,
                    store: store,
                    removingAudio: settings.removeAudioAfterTranscription
                )
            } catch ArtifactRecoveryError.speakerReviewPending {
                // Keep source audio available until every detected speaker is reviewed.
            }
            try await purgeExpiredArtifacts(store: store)
            recoverableArtifacts = try artifactRecovery.items()
            recentCalls = try await store.recentCalls(limit: 5)
            return .ready
        }
    }

    /// Closes out recordings that an earlier launch left open.
    ///
    /// A call row is written before the microphone opens, so a crash or a force quit leaves a call
    /// that still says it is recording. Nothing will ever finish it, and until this runs the
    /// popover shows it as a live recording and counts it against the five recent calls. The audio
    /// is kept: it moves to Recently Deleted, where it can be restored for a day, because the
    /// person may still want the file even though the app cannot finish it.
    ///
    /// The repair is skipped in a layout render, which must not write anything, and when another
    /// copy of the app is running, whose recording is genuinely in progress.
    /// The unfinished calls that cannot be finished.
    ///
    /// A stage needs its input. Transcription and speaker detection need the audio; the last two
    /// stages need the written transcript. When both are gone the call is a stub with a start time:
    /// every retry fails the same way, on the same missing file. Those are reported here so the
    /// Recovery pane can stop promising a retry and offer to clear the row instead.
    private func unfinishableJobs(store: CallStore) async throws -> Set<CallID> {
        var result: Set<CallID> = []
        for job in processingJobs where job.executionState != .complete {
            guard let call = try await store.call(id: job.callID) else { continue }
            if Self.audioIsOnDisk(call) { continue }
            let markdown = try await store.transcript(for: job.callID).map {
                URL(filePath: $0.markdownPath)
            }
            if let markdown, Self.isNonemptyFile(markdown) { continue }
            result.insert(job.callID)
        }
        return result
    }

    private static func isNonemptyFile(_ url: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return false
        }
        return (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0
    }

    /// Whether the audio of a call is still on disk.
    ///
    /// The stored path is the file a person plays the call from, and that file is written only
    /// once the person has chosen to keep the audio — after the transcript, which reads the two
    /// sides of the call rather than the mix. So a call's audio is on disk when that file is there,
    /// and also while either recorded side is: a call is not unfinishable just because its
    /// playable file has not been written yet.
    private static func audioIsOnDisk(_ call: CallRecord) -> Bool {
        guard let audioPath = call.audioPath else { return false }
        if FileManager.default.fileExists(atPath: audioPath) { return true }
        let tracks = MediaFinalizer.existingTracks(
            in: URL(filePath: audioPath).deletingLastPathComponent()
        )
        return tracks.system != nil || tracks.microphone != nil
    }

    /// Writes the file a person plays a call from, for the calls whose audio is kept.
    ///
    /// Mixing the two sides is a second encode of the whole call — minutes of work on a long
    /// meeting — and no stage of the pipeline reads it: the transcriber reads the sides apart. It
    /// therefore runs here, after the transcript exists, and only for a call whose audio stays. A
    /// failure costs the playable file and nothing else, so it is a line in the log.
    private func writePlayableMixWhenAudioIsKept(_ callID: CallID, store: CallStore) async {
        guard !settings.removeAudioAfterTranscription, let pipeline else { return }
        do {
            guard
                let call = try await store.call(id: callID),
                let audioPath = call.audioPath
            else { return }
            let directory = URL(filePath: audioPath).deletingLastPathComponent()
            let tracks = MediaFinalizer.existingTracks(in: directory)
            guard tracks.system != nil || tracks.microphone != nil else { return }
            _ = try await pipeline.finalizer.writeCompatibilityMix(
                system: tracks.system,
                microphone: tracks.microphone,
                destination: directory
            )
        } catch {
            Logger(subsystem: "local.callrecorder.app", category: "processing")
                .notice(
                    "the playable audio of the call was not written: (error.localizedDescription, privacy: .public)"
                )
        }
    }

    /// Clears a call whose unfinished job has no input left. Nothing else is removed: such a call
    /// has no audio file and no transcript file, which is why it is in this list.
    func removeUnfinishableCall(_ callID: CallID) async {
        await removeUnfinishableCalls([callID])
    }

    /// Removes several unfinished calls in one pass.
    ///
    /// The store deletes one call per transaction, and the metadata is refreshed once at the end,
    /// so a list of six rows does not redraw the window between deletes. The wording counts the
    /// rows for the same reason the dialog does: six names on one screen, one decision.
    func removeUnfinishableCalls(_ callIDs: [CallID]) async {
        guard let store else { return }
        guard !callIDs.isEmpty else { return }
        do {
            for callID in callIDs {
                try await store.deleteCall(callID)
            }
            try await refreshMetadata(from: store)
            recoveryMessage = callIDs.count == 1
                ? "The unfinished call was removed from the list."
                : "\(callIDs.count) unfinished calls were removed from the list."
        } catch {
            report(error, context: "Remove Unfinished Call", category: .recovery)
        }
    }

    private func closeInterruptedRecordings(store: CallStore) async {
        guard !Self.isPreviewMode else { return }
        guard !anotherCopyIsRunning else { return }
        do {
            let interrupted = try await store.interruptedRecordings()
            guard !interrupted.isEmpty else { return }
            var keptAudio = 0
            for recording in interrupted {
                if let directory = sessionDirectory(for: recording),
                   FileManager.default.fileExists(atPath: directory.path) {
                    _ = try? artifactRecovery.discardCall(
                        recording.callID,
                        sourceDirectory: directory,
                        kind: .interruptedRecording
                    )
                    keptAudio += 1
                }
                // The row goes as well. A recording that cannot be finished has no stage to retry
                // and no transcript to keep, so leaving it would be a row that never changes.
                try await store.deleteCall(recording.callID)
            }
            recoverableArtifacts = try artifactRecovery.items()
            recoveryMessage = keptAudio == 1
                ? "A recording did not finish last time. Its audio is in Recently Deleted."
                : "\(keptAudio) recordings did not finish last time. Their audio is in Recently Deleted."
            Logger(subsystem: "local.callrecorder.app", category: "recovery")
                .notice("closed \(interrupted.count, privacy: .public) interrupted recordings")
        } catch {
            report(error, context: "Close Interrupted Recordings", category: .recovery)
        }
    }

    /// Where a session kept its working files: the folder named after the call, or the folder
    /// named after the minute the call started. Both namings are still in use on disk, so both are
    /// checked. The folder must be the only candidate that exists.
    private func sessionDirectory(for recording: CallStore.InterruptedRecording) -> URL? {
        let root = URL(filePath: settings.outputDirectory, directoryHint: .isDirectory)
        let candidates = [
            root.appending(path: recording.callID.rawValue.uuidString, directoryHint: .isDirectory),
            root.appending(
                path: CallRecorderFolderNameFormatter.string(from: recording.startedAt),
                directoryHint: .isDirectory
            ),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// True when a second copy of the app is open, which owns its own recording. A copy built from
    /// the command line has no bundle identifier; it also never records, so it is not a conflict.
    private var anotherCopyIsRunning: Bool {
        guard let identifier = Bundle.main.bundleIdentifier else { return false }
        let current = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains { $0.processIdentifier != current }
    }

    private func loadMetadata() async {
        guard let store else {
            errorMessage = "The local database could not be opened."
            return
        }
        do {
            try await store.migrate()
            _ = try await store.resetInterruptedSpeakerReviewRequests()
            try await ensureLocalParticipant(in: store)
            _ = try await store.reconcileFailedIndexingJobs()
            await closeInterruptedRecordings(store: store)
            // Reading the voiceprint key raises a keychain prompt. A layout review neither
            // needs the voice profiles nor should ask for a password, so it skips them.
            if Self.isPreviewMode {
                await startPreviewVoiceIdentity(store: store)
            } else {
                startVoiceIdentity(store: store)
            }
            await refreshSpeakerAnalysisIssues()
            let completed = Set(try await store.processingJobs().filter {
                $0.stage == .ready && $0.executionState == .complete
            }.map(\.callID))
            for issue in speakerAnalysisIssues where issue.canRetry && completed.contains(issue.callID) {
                if try artifactRecovery.items().contains(where: { $0.callID == issue.callID }) {
                    try artifactRecovery.restore(issue.callID)
                }
                // The answer is read and dropped: a job that is queued or running already has the
                // work on its way, and letting that refusal reach the catch would report a launch
                // failure for a state that repairs itself.
                _ = try await store.requestSpeakerAnalysis(callID: issue.callID)
            }
            try await purgeExpiredArtifacts(store: store)
            await recoverLegacyReadyArtifacts(store: store)
            _ = try await store.queuePendingParticipantJobs()
            try await refreshMetadata(from: store)
        } catch {
            report(error, context: "Database Startup", category: .database)
        }
        metadataIsLoaded = true
    }


    /// Loads the voice-profile key away from the main thread. Reading it can raise a keychain
    /// access prompt, and the menu bar must stay usable while that prompt waits for an answer.
    ///
    /// The read is given a deadline. A keychain dialog does not time out, so on a locked screen or
    /// behind another window the read waits forever: no error is raised, nothing is logged, and
    /// every feature that needs the key is quietly absent. The app said the storage was available
    /// throughout, because nothing had failed yet. The deadline turns "still waiting" into a state
    /// the surfaces can show, and the user can then answer the dialog or unlock the Mac.
    private func startVoiceIdentity(store: CallStore) {
        setVoiceIdentityState(.checking)
        // Where this run keeps the key is settled here, where the app's own folder is known, so the
        // read itself can happen away from the main actor.
        let keyLocation = VoiceprintKeyChoice.forThisRun(
            applicationDirectory: applicationDirectory
        )
        Task.detached { [weak self] in
            do {
                // A development run reads a file instead of the keychain, so no password dialog
                // appears for a program the keychain has never seen.
                let speakers = try await SpeakerStore.production(
                    store: store,
                    keyLocation: keyLocation
                )
                _ = try await speakers.purgeExpiredPending()
                _ = try await speakers.purgeExpiredProfileRecovery()
                await self?.activateSpeakerStore(speakers)
            } catch {
                await self?.speakerStoreUnavailable(error)
            }
        }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.keychainPatience))
            await self?.reportKeychainStillWaitingIfNeeded()
        }
    }

    /// How long a keychain read may take before the app tells the user it is waiting.
    ///
    /// Long enough that an ordinary read, which returns in milliseconds, never reaches it, and
    /// short enough that the state is reported while the user is still looking at the screen.
    static let keychainPatience: Double = 8

    private func reportKeychainStillWaitingIfNeeded() {
        guard case .checking = voiceIdentityState else { return }
        setVoiceIdentityState(.waitingForPermission)
    }

    /// The one place the state changes, so every change is also recorded outside the app.
    private func setVoiceIdentityState(_ state: VoiceIdentityState) {
        voiceIdentityState = state
        Self.recordVoiceIdentityState(state)
    }

    /// Gives a layout review the speaker reviews without the keychain.
    ///
    /// The key guards the stored voice profiles, and reading it raises a prompt that a review must
    /// not trigger. The review list itself is a plain read of the assignments, and a suggestion
    /// that was already stored is shown as it stands. The renderer therefore drew "Nothing to
    /// review" over a database holding nine unresolved speakers, and the cards a person actually
    /// works in were never visible in a picture. This builds a store whose key cannot decrypt
    /// anything and reads the list, which is the part a review needs; nothing here writes.
    private func startPreviewVoiceIdentity(store: CallStore) async {
        guard let cipher = try? VoiceprintCipher(keyData: Data(repeating: 0, count: 32)) else {
            return
        }
        speakerStore = SpeakerStore(store: store, cipher: cipher)
        voiceIdentityError = nil
        setVoiceIdentityState(Self.previewVoiceIdentityState)
        if let notice = Self.previewRecoveryMessage {
            if ProcessInfo.processInfo.environment["CALL_RECORDER_NOTICE_KIND"]?.lowercased()
                == "problem" {
                announceProblem(notice)
            } else {
                recoveryMessage = notice
            }
        }
        await refreshSpeakerReviews()
    }

    /// Lets a render show the popover saying what an action just did.
    ///
    ///     CALL_RECORDER_NOTICE="Recording moved to Recently Deleted for 24 hours." scripts/preview.sh
    ///
    /// The band exists because the actions that set this message are all taken from the popover and
    /// all of them used to change the surface silently. Reaching the real state means discarding a
    /// recording, so the render is the only way to check the wording and the layout of a message
    /// that is on screen for twelve seconds.
    private static var previewRecoveryMessage: String? {
        guard isPreviewMode else { return nil }
        let text = ProcessInfo.processInfo.environment["CALL_RECORDER_NOTICE"]
        return (text?.isEmpty ?? true) ? nil : text
    }

    /// Lets a render show the two blocked states, which are otherwise unreachable outside a real
    /// keychain dialog.
    ///
    ///     CALL_RECORDER_VOICE_STATE=waiting scripts/preview.sh
    ///
    /// The states exist because a keychain read can park on a dialog with nothing on screen saying
    /// so. A picture of that screen is the only way to check that it says the right thing, and
    /// waiting for a real dialog is not a review anyone can repeat.
    private static var previewVoiceIdentityState: VoiceIdentityState {
        guard isPreviewMode else { return .available }
        return switch ProcessInfo.processInfo.environment["CALL_RECORDER_VOICE_STATE"]?.lowercased() {
        case "waiting": .waitingForPermission
        case "checking": .checking
        case "unavailable": .unavailable
        default: .available
        }
    }

    private func activateSpeakerStore(_ speakers: SpeakerStore) async {
        speakerStore = speakers
        voiceIdentityError = nil
        setVoiceIdentityState(.available)
        do {
            // Recompute suggestions the moment the voices can be read. Without this the list
            // keeps whatever the last run wrote: a call whose stored suggestion named somebody
            // who is not on it stayed on screen until a review window happened to open, which
            // can be days later.
            _ = try await speakers.rematchUnresolvedReviews()
        } catch {
            report(error, context: "Speaker Rematch", category: .processing)
        }
        await refreshSpeakerReviews()
        await refreshSpeakerReviewEvidence()
        // The speaker-name check deliberately does not run here. Handing a named voice back to
        // Review is a question only the person can answer, and asking it unprompted at launch put
        // voices they had already named on finished calls back into the queue: on 2026-10-02 three
        // voices from calls closed days earlier came back this way, their audio already given up,
        // and one of them carried lines its reader had moved onto a person by hand. The check
        // stays in Settings, where it runs only when the person asks for it.
        await finishCallsWaitingForVoiceIdentity()
    }

    /// Asks again for the calls that were waiting for the voice-profile key to be read.
    ///
    /// A separation that ran while the profiles could not be opened failed the call outright. On
    /// 2026-09-24 the 11:13 call was refused five times over half an hour while macOS waited for an
    /// answer to its dialog, and when the key was finally read nothing asked again, so a call whose
    /// only problem had been the locked key stayed failed. Reading the key is the moment that
    /// reason goes away, which makes it the moment to ask.
    private func finishCallsWaitingForVoiceIdentity() async {
        guard let store else { return }
        await refreshSpeakerAnalysisIssues()
        let waiting = speakerAnalysisIssues.filter { $0.canRetry && $0.waitedForVoiceIdentity }
        guard !waiting.isEmpty else { return }
        var queued = 0
        for issue in waiting {
            do {
                _ = try await store.requestSpeakerAnalysis(callID: issue.callID)
                queued += 1
            } catch {
                report(error, context: "Speaker Detection After Key Read", category: .processing)
            }
        }
        guard queued > 0 else { return }
        recoveryMessage = queued == 1
            ? "Separating the voices of the call that was waiting for the key."
            : "Separating the voices of " + String(queued) + " calls that were waiting for the key."
        await processor?.processNext()
    }

    private func speakerStoreUnavailable(_ error: any Error) {
        speakerStore = nil
        guard !Self.isDeclinedKeychainRead(error) else {
            // The dialog was answered with Cancel. Nothing is broken and the key is where it was,
            // so this is a wait for permission rather than a fault, and it is not written down as
            // the app's last error: on 2026-09-24 a cancelled dialog did that and woke the fault
            // watcher, which is built to wake on faults and not on choices.
            voiceIdentityError = nil
            setVoiceIdentityState(.waitingForPermission)
            return
        }
        voiceIdentityError = DiagnosticsReporter.redacted(error: String(reflecting: error))
        setVoiceIdentityState(.unavailable)
        report(error, context: "Voice Identity Startup", category: .processing)
    }

    /// Whether a keychain read was declined rather than failed.
    ///
    /// Written out because both places that read the key need the same answer: the launch read and
    /// the one the user starts from a surface.
    private static func isDeclinedKeychainRead(_ error: any Error) -> Bool {
        (error as? VoiceprintKeyStoreError)?.isUserDecline == true
    }

    private func ensureLocalParticipant(in store: CallStore) async throws {
        let savedParticipants = try await store.listParticipants()
        if
            let localID = settings.localParticipantID,
            savedParticipants.contains(where: { $0.id == localID })
        {
            return
        }
        let localName = Self.defaultLocalParticipantName
        let existing = savedParticipants.first {
            $0.name.compare(localName, options: [.caseInsensitive, .diacriticInsensitive])
                == .orderedSame
        }
        let local: Participant
        if let existing {
            local = existing
        } else {
            local = try await store.upsertParticipant(name: localName)
        }
        settings.localParticipantID = local.id
    }

    /// The name a fresh install files the user's own voice under.
    ///
    /// It is deliberately generic: a first run must not copy the macOS account name into
    /// transcripts and voice profiles without being asked. The person can be renamed at any
    /// time in the Participants pane, and an install that already chose a name keeps it.
    private static let defaultLocalParticipantName = "Me"

    private func refreshMetadata(from store: CallStore) async throws {
        participants = try await store.listParticipants()
        glossary = try await store.listGlossaryTerms()
        glossaryUsage = try await store.glossaryUsageCounts()
        namedParticipants = try await store.namedParticipantsByCall()
        callParticipants = try await store.participantsByCall()
        // A review that offers the wrong people is hard to tell from one that offers the right
        // ones, because both draw the same menu. Recording the counts makes the difference visible
        // from outside the app: a call whose people were never saved shows as zero here even
        // though the picker still lists everyone.
        let callsWithPeople = callParticipants.count
        let mostOnOneCall = callParticipants.values.map(\.count).max() ?? 0
        Logger(subsystem: "local.callrecorder.app", category: "speakers")
            .debug("speaker review candidates: \(callsWithPeople, privacy: .public) call(s) carry people, \(mostOnOneCall, privacy: .public) most")
        recentCalls = try await store.recentCalls(limit: 5)
        processingJobs = try await store.processingJobs()
        processingCallSummaries = try await store.callSummaries(
            ids: processingJobs.map(\.callID)
        )
        unfinishableCallIDs = try await unfinishableJobs(store: store)
        recoverableArtifacts = try artifactRecovery.items()
        speakerReviews = try await speakerStore?.unresolvedReviews() ?? []
        voiceProfileSummaries = try await speakerStore?.profileSummaries() ?? []
        await refreshSpeakerAnalysisIssues()
        // Last, so it also clears the lists the reads above filled. A new install has no calls, no
        // reviews, no voices, and nothing processing, and the popover draws a different shape for
        // each of those: this is what makes a render of it possible without deleting a library.
        if Self.isEmptyLibraryPreview { clearLibraryForPreview() }
    }

    /// Hides the library from a render, so the first screen of a new install can be looked at.
    func clearLibraryForPreview() {
        recentCalls = []
        processingJobs = []
        processingCallSummaries = [:]
        unfinishableCallIDs = []
        recoverableArtifacts = []
        speakerReviews = []
        voiceProfileSummaries = []
        speakerAnalysisIssues = []
        speakerReviewCallIDs = []
        speakerCallScreenshots = [:]
        speakerTimelines = [:]
        speakerReviewEvidence = [:]
        glossaryUsage = [:]
    }

    /// Adds a call whose speaker detection failed, for a render of the popover with both the
    /// voices waiting on a name and the calls that produced no voice at all.
    ///
    /// The live library has voices to name and no failed detection, so the row for the second
    /// condition could not be seen at all. A branch that cannot be looked at is a branch that
    /// cannot be checked, and this one was an else-if that hid whenever the first was drawn.
    /// Builds one review card from a real call, for a render.
    ///
    /// The review window draws whatever the database holds as still waiting, and the live library
    /// has nothing waiting: every voice in it has been named, and the ones that were not are kept
    /// anonymous. The card is therefore the one surface that cannot be seen at all from this Mac's
    /// data, including the state this seed exists for — an excerpt already moved onto somebody
    /// else. Nothing is written: the review and its excerpts live in memory for the render.
    func seedPreviewReviewCard() async {
        guard Self.isPreviewMode, let store else { return }
        let overridesSeed = ProcessInfo.processInfo.environment["CALL_RECORDER_MOVED_LINES"] == "1"
        for call in recentCalls {
            guard
                let record = try? await store.transcript(for: call.id),
                let document = try? JSONDecoder().decode(
                    NormalizedTranscript.self,
                    from: Data(contentsOf: URL(filePath: record.jsonPath))
                ),
                let speakerIndex = document.segments
                    .filter({ $0.source != .microphone && $0.speakerIndex != nil })
                    .map(\.speakerIndex!)
                    .max()
            else { continue }
            let clusterID = SpeakerClusterID(rawValue: UUID())
            let onCall = callParticipants[call.id] ?? []
            guard let person = onCall.first else { continue }
            speakerReviewCallDates[call.id] = call.startedAt
            speakerReviews = [
                SpeakerReviewItem(
                    clusterID: clusterID,
                    callID: call.id,
                    speakerIndex: speakerIndex,
                    speakerLabel: "SPEAKER_\(speakerIndex)",
                    speechDurationMilliseconds: 58_000,
                    suggestedParticipantID: nil,
                    state: .unknown,
                    createdAt: call.startedAt
                )
            ]
            // The recording, resolved the way the window resolves it. The markdown of a call is
            // written beside the call's folder as well as inside it, so the folder the markdown
            // sits in is the call's folder only by coincidence: read that way, a render of this
            // card drew samples whose play button said the recording was unavailable, because it
            // was looking for system.m4a in the recordings root.
            let callDirectory =
                (try? await store.call(id: call.id))?.audioPath
                .map { URL(filePath: $0).deletingLastPathComponent() }
                ?? URL(filePath: record.jsonPath).deletingLastPathComponent()
            let audioURL = SpeakerReviewPlayback.resolveAudio(
                callID: call.id,
                callDirectory: callDirectory,
                recoverableArtifacts: recoverableArtifacts,
                fileExists: { FileManager.default.fileExists(atPath: $0.path) }
            )
            let excerpts = SpeakerReviewPlayback.excerpts(
                from: document.segments,
                speakerIndex: speakerIndex
            )
            var overrides: [SpeakerLineOverride] = []
            if overridesSeed, excerpts.count > 1 {
                overrides = [
                    SpeakerLineOverride(
                        callID: call.id,
                        startMs: excerpts[1].startMs,
                        endMs: excerpts[1].endMs,
                        participantID: person.id,
                        speakerName: person.name
                    )
                ]
            }
            speakerReviewEvidence[clusterID] = SpeakerReviewPlayback.Evidence(
                excerpts: excerpts,
                audioURL: audioURL,
                overrides: overrides
            )
            // The timeline a render shows, built from the invented transcript this home holds.
            speakerTimelines[call.id] = SpeakerTimeline.build(
                segments: document.segments,
                reviews: speakerReviews
            )
            speakerCallScreenshots[call.id] = ScreenshotArchive.read(in: callDirectory)
            speakerReviewCallIDs = [call.id]
            if let audioURL { speakerCallAudioURLs[call.id] = audioURL }
            previewSeededReviewCard = true
            return
        }
        seedInventedReview()
    }

    /// The call a preview home without a recording of its own is drawn with.
    ///
    /// The review window reads the store, so a home that has never recorded a call had nothing to
    /// draw and the render showed "Nothing to review" over the window whose layout was the thing
    /// being looked at. The invented call arrives the way a real one does: two voices already
    /// named, two waiting, and the timeline that draws all four. Nothing is written down.
    private func seedInventedReview() {
        // The invented library lives in memory, and opening the review window asks the store a
        // question the store answers with an empty list, which clears it. The call this render
        // names is therefore invented here rather than read from the list above.
        let callID = recentCalls.first?.id ?? CallID(rawValue: UUID())
        let startedAt = recentCalls.first?.startedAt ?? Date.now.addingTimeInterval(-3_600 * 5)
        let segments = Self.previewReviewSegments
        speakerReviewCallDates[callID] = startedAt
        // Every voice the invented call holds, not only the ones waiting to be named. The picture
        // draws all of them, and a voice on the picture is one the window has to be able to act on,
        // which is what the cluster behind each row is for.
        //
        // Which voices wait follows from the invented cast rather than from a second list of
        // indices: a voice with one of the invented people on it is named, and a voice without one
        // is waiting. Two lists that disagree draw a voice marked as named with nobody named on it,
        // which is a card the app cannot produce and a state a check would read as a fault.
        //
        // The library seed runs before the metadata load that follows it, and that load replaces the
        // invented cast with the people the throwaway home holds, which is a home with nobody but
        // "Me" in it. The invented call's voices are named after the cast, so it is put back with
        // the call: without it every voice of the call would wait for a name, and a render of the
        // window would show the one state that explains no fault at all. A render of a real library
        // keeps the people it has, because the call it draws is a real one.
        if Self.previewHomeDirectory() != nil {
            let known = Set(participants.map(\.name))
            participants += Self.previewParticipants.filter { !known.contains($0.name) }
            // The people who were on the invented call, so its roster reads like a real call's and
            // the picker puts them first: a voice is offered the call's own people before the rest.
            if let call = recentCalls.first {
                callParticipants[call.id] = participants.filter {
                    call.participantNames.contains($0.name)
                }
            }
        }
        var byCluster: [SpeakerClusterID: SpeakerReviewItem] = [:]
        var waitingItems: [SpeakerReviewItem] = []
        for index in Self.previewReviewVoices {
            let person = Self.previewReviewNames[index].flatMap { name in
                participants.first { $0.name == name }?.id
            }
            let review = SpeakerReviewItem(
                clusterID: SpeakerClusterID(rawValue: UUID()),
                callID: callID,
                speakerIndex: index,
                speakerLabel: "SPEAKER_\(index)",
                speechDurationMilliseconds: Self.previewReviewSpeechMs[index] ?? 30_000,
                suggestedParticipantID: person,
                state: person == nil ? .unknown : .automatic,
                createdAt: startedAt
            )
            byCluster[review.clusterID] = review
            if person == nil { waitingItems.append(review) }
        }
        speakerReviews = waitingItems
        // The samples, the picture, and the recording of every voice, read by the same rule the
        // window reads a real call by. A seed that built its own evidence for every one of its
        // voices drew a picture the window could not draw, and the fault in the rule (evidence
        // loaded for the waiting voices alone, so a clicked name said "Loading samples…" for ever)
        // stayed invisible in every render of this window.
        let reading = speakerCallReading(
            callID: callID,
            document: NormalizedTranscript(
                callId: callID.rawValue.uuidString,
                language: "en",
                model: "preview",
                participants: [],
                glossary: [],
                segments: segments
            ),
            callDirectory: Self.previewHomeDirectory() ?? URL(filePath: NSTemporaryDirectory()),
            waiting: waitingItems,
            everyVoice: Array(byCluster.values)
        )
        speakerReviewsByCluster = reading.voices
        speakerReviewEvidence = reading.evidence
        speakerTimelines[callID] = reading.timeline
        speakerCallScreenshots[callID] = reading.screenshots
        speakerReviewCallIDs = [callID]
        previewSeededReviewCard = true
    }

    /// How long each invented voice spoke, as the card counts it.
    private static let previewReviewSpeechMs: [Int: Int] = [1: 41_000, 3: 12_000, 9: 22_000]

    /// The cluster behind one voice of the picture a render has seeded, so it can draw it clicked.
    ///
    /// The renderer names the voice by its speaker index, which is what the picture and the cards
    /// are drawn by, and the cluster is what a click carries. It is read from the seeded picture
    /// rather than from the call, because the render's call is invented and has no row in the list.
    func previewSeededClusterID(speakerIndex: Int) -> SpeakerClusterID? {
        speakerTimelines.values
            .flatMap(\.lanes)
            .first { $0.speakerIndex == speakerIndex }?
            .clusterID
    }

    /// The voices of the invented call, and the people they are named after.
    ///
    /// Twelve of them, which is the most the picture shows before it scrolls: the cap it used to
    /// draw was eight, so a render with twelve is a render of the fault that hid Speaker 17 and
    /// Speaker 3 from a call that held them.
    ///
    /// Three of the twelve are missing from the map, and those are the voices that wait for a name,
    /// which is one row in the picture and one card under it per waiting voice. A voice with no
    /// person here is a voice the review window has to be able to name, and one with a person is a
    /// voice it has to be able to rename, which is the other half of the fault.
    static let previewReviewVoices = Array(0...11)
    static let previewReviewNames: [Int: String] = [
        0: "Dana Holt", 2: "Ilya Marsh", 4: "Ravi Menon", 5: "Noor Aziz", 6: "Tomas Berg",
        7: "Lena Fischer", 8: "Omar Haddad", 10: "Sofia Lang", 11: "Jonas Reed",
    ]

    /// The invented conversation a render of the review window shows.
    ///
    /// It is written out rather than generated so both renders of the window say the same thing.
    /// The gaps are seconds wide, which is what makes the timeline a picture of turns rather than
    /// one bar: the rows only join runs that no other voice speaks inside.
    private static var previewReviewSegments: [TranscriptSegment] {
        let script: [(voice: Int, start: Double, end: Double, text: String)] = [
            (0, 2.0, 9.4, "Thanks for joining. Let us take the Globex rate change first."),
            (1, 10.0, 13.6, "The new card lands on the first of October."),
            (0, 14.2, 21.0, "Does the surcharge move with it, or is that billed separately?"),
            (2, 21.6, 33.5, "The surcharge moves with the card. The fuel index is the exception."),
            (1, 34.0, 41.2, "Initech wants the mapping sheet before the change lands."),
            (0, 42.0, 52.6, "Send it Friday. I want the last column settled before then."),
            (3, 53.4, 63.0, "I will check the invoice numbers and put them on the ticket."),
            (2, 63.8, 78.4, "The duplicate charge on the July invoices needs its own line."),
            (1, 79.0, 90.5, "Understood. I will write both of them up today."),
            (3, 95.0, 101.4, "Send the sheet to me and I will check the columns."),
            (0, 120.0, 132.0, "Then let us finish there. Same time next week."),
            (4, 150.0, 168.0, "The carrier feed lands at four, so the sheet is stale by evening."),
            (5, 174.0, 190.0, "I can hold the export until six and send one file."),
            (6, 198.0, 214.0, "That works. The warehouse counts on the evening file."),
            (7, 240.0, 268.0, "Two invoices came in under the old rate and both were paid."),
            (8, 276.0, 295.0, "Then the difference is a credit note, not a second charge."),
            (9, 320.0, 342.0, "I will take the credit note and check the ledger afterwards."),
            (10, 400.0, 430.0, "The scanner in the Android app reads the label twice on a reprint."),
            (11, 438.0, 470.0, "It reads the second label because the first scan stays in the queue."),
            (4, 700.0, 724.0, "That would explain the duplicate rows in the morning report."),
            (6, 1_100.0, 1_140.0, "Let us take the last two items off the agenda and close."),
        ]
        let names = Self.previewReviewNames
        let voices = script.map { line in
            TranscriptSegment(
                startMs: Int(line.start * 1_000),
                endMs: Int(line.end * 1_000),
                text: line.text,
                speakerIndex: line.voice,
                source: .system,
                speakerName: names[line.voice]
            )
        }
        // The person recording, on the invented call's own microphone track: it carries no voice
        // number and the name the app knows, and the picture draws it as the row that says which
        // words of the call are the user's. Without it a render showed the picture the user met on
        // 2026-09-24, in which his own speech had no row and he read it out of the remote voice
        // whose bars run under it.
        let local: [(start: Double, end: Double, text: String)] = [
            (9.6, 14.0, "I will take the rate change and the surcharge on one line."),
            (63.2, 73.0, "Both invoices were paid, so the sheet needs the credit."),
            (133.0, 149.5, "Then we are done, and the carrier feed can wait until four."),
        ]
        return (voices + local.map { line in
            TranscriptSegment(
                startMs: Int(line.start * 1_000),
                endMs: Int(line.end * 1_000),
                text: line.text,
                speakerIndex: nil,
                source: .microphone,
                speakerName: Self.defaultLocalParticipantName
            )
        }).sorted { $0.startMs < $1.startMs }
    }

    func seedPreviewSpeakerIssue() {
        speakerAnalysisIssues.append(
            SpeakerAnalysisIssue(
                callID: CallID(rawValue: UUID()),
                startedAt: Date(timeIntervalSinceNow: -3_600 * 20),
                canRetry: true,
                audioAvailable: true,
                waitedForVoiceIdentity: false,
                message: "Speaker detection failed. Audio and text are safe.",
                details: nil
            )
        )
    }

    /// Puts two calls with the same people on the same day at the top of the list, for a render
    /// of the rows that used to read alike.
    ///
    /// Nine such pairs sit in the recent library, and every one of them is older than a day, so
    /// a render of the live data never contained one: the five calls a render shows are either
    /// from today or from different days. The fault was therefore invisible in every picture of
    /// the popover that had been taken, and this seeded render is the only way to look at the
    /// row that changed.
    func seedPreviewRepeatedRows() {
        let calendar = Calendar(identifier: .gregorian)
        let day = calendar.date(byAdding: .day, value: -5, to: Date.now) ?? Date.now
        let later = calendar.date(bySettingHour: 15, minute: 12, second: 0, of: day) ?? day
        let earlier = calendar.date(bySettingHour: 13, minute: 47, second: 0, of: day)
            ?? day.addingTimeInterval(-7_500)
        let people = ["Alex Dawson", "Emma (Liz)", "Sam Rivers"]
        recentCalls.insert(
            RecentCallSummary(
                id: CallID(rawValue: UUID()),
                startedAt: later,
                endedAt: later.addingTimeInterval(1_200),
                status: .ready,
                participantNames: people,
                hasTranscript: true
            ),
            at: 0
        )
        recentCalls.insert(
            RecentCallSummary(
                id: CallID(rawValue: UUID()),
                startedAt: earlier,
                endedAt: earlier.addingTimeInterval(1_800),
                status: .ready,
                participantNames: people,
                hasTranscript: true
            ),
            at: 1
        )
    }

    /// Fills a render with a small invented library.
    ///
    /// A render against the real library is the useful one while developing, and its picture
    /// cannot be published: it carries somebody's call history and their colleagues' names. The
    /// release renderer points the model at a throwaway home and asks for this instead, so the
    /// pictures in the README can show the panes without showing anyone.
    func seedPreviewLibrary() {
        participants = Self.previewParticipants
        glossary = [
            GlossaryTerm(
                id: GlossaryTermID(rawValue: UUID()),
                preferred: "Globex",
                aliases: ["Globexx", "Globe X", "Globe-X"]
            ),
            GlossaryTerm(
                id: GlossaryTermID(rawValue: UUID()),
                preferred: "Initech",
                aliases: ["IniTech", "Initech Systems"]
            ),
        ]
        glossaryUsage = ["globex": 6, "initech": 2]
        let now = Date.now
        recentCalls = [
            RecentCallSummary(
                id: CallID(rawValue: UUID()),
                startedAt: now.addingTimeInterval(-3_600 * 5),
                // Lengths are part of what a row says, so the invented library carries three of
                // them that read differently: an hour and change, minutes, and a long call.
                endedAt: now.addingTimeInterval(-3_600 * 5 + 3_862),
                status: .ready,
                participantNames: ["Dana Holt", "Ilya Marsh"],
                hasTranscript: true
            ),
            RecentCallSummary(
                id: CallID(rawValue: UUID()),
                startedAt: now.addingTimeInterval(-3_600 * 27),
                endedAt: now.addingTimeInterval(-3_600 * 27 + 751),
                status: .ready,
                participantNames: ["Priya Raman"],
                hasTranscript: true
            ),
            RecentCallSummary(
                id: CallID(rawValue: UUID()),
                startedAt: now.addingTimeInterval(-3_600 * 50),
                endedAt: now.addingTimeInterval(-3_600 * 50 + 6_726),
                status: .ready,
                participantNames: ["Dana Holt", "Priya Raman", "Ilya Marsh"],
                hasTranscript: true
            ),
        ]
    }

    /// The people of the invented library, and the cast of the invented call the review window draws.
    ///
    /// The cast is the invented call's speakers: a voice the review window names is named after one
    /// of these people, and the picker on its card offers them. A render with a voice but no people
    /// would draw a name picked from an empty list, which is not a state the app can reach.
    static let previewParticipants: [Participant] = [
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Dana Holt",
            role: "Operations",
            company: "Globex Freight",
            email: "dana@globex.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Ilya Marsh",
            role: "Engineering",
            company: "Globex Freight",
            email: "ilya@globex.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Priya Raman",
            role: "Customer support",
            company: "Initech",
            email: "priya@initech.example"
        ),
        // The rest of the invented call's cast. The review window draws a call with twelve
        // voices, and a voice whose person is not in this list would be drawn as named with
        // nobody named on it: the people here are what makes the named rows of that picture
        // the same shape as the named rows of a real call.
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Ravi Menon",
            role: "Warehouse",
            company: "Globex Freight",
            email: "ravi@globex.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Noor Aziz",
            role: "Finance",
            company: "Initech",
            email: "noor@initech.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Tomas Berg",
            role: "Carrier relations",
            company: "Globex Freight",
            email: "tomas@globex.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Lena Fischer",
            role: "Support",
            company: "Initech",
            email: "lena@initech.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Omar Haddad",
            role: "Engineering",
            company: "Globex Freight",
            email: "omar@globex.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Sofia Lang",
            role: "Finance",
            company: "Globex Freight",
            email: "sofia@globex.example"
        ),
        Participant(
            id: ParticipantID(rawValue: UUID()),
            name: "Jonas Reed",
            role: "Operations",
            company: "Initech",
            email: "jonas@initech.example"
        ),
    ]

    private func refreshMetadataFromProcessor() async {
        guard let store else { return }
        do {
            try await refreshMetadata(from: store)
        } catch {
            report(error, context: "Processing Refresh", category: .processing)
        }
    }

    private func confirmSpeakerReview(
        _ review: SpeakerReviewItem,
        participantID: ParticipantID
    ) async -> String? {
        guard reviewingSpeakerIDs.insert(review.clusterID).inserted else { return "Speaker confirmation is already running." }
        defer { reviewingSpeakerIDs.remove(review.clusterID) }
        guard let store, let speakerStore else {
            let error = SpeakerReviewError.identityUnavailable
            report(error, context: "Speaker Confirm")
            return String(reflecting: error)
        }
        var revision: TranscriptRevision?
        let priorParticipants = (try? await store.participants(for: review.callID)) ?? []
        do {
            guard let participant = try await store.listParticipants().first(where: {
                $0.id == participantID
            }) else { throw SpeakerReviewError.participantUnavailable }
            try await speakerStore.confirm(
                clusterID: review.clusterID,
                participantID: participantID
            )
            revision = try await rewriteTranscript(
                for: review,
                naming: participant,
                store: store
            )
            revision = nil
            try await refreshMetadata(from: store)
            await finalizeReviewedCallIfReady(review.callID, store: store)
            await processor?.processNext()
            return nil
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            if let revision { try? transcriptRevisionManager.restore(revision) }
            try? await speakerStore.reopen(review)
            try? await store.setParticipants(priorParticipants.map(\.id), for: review.callID)
            report(error, context: "Speaker Confirm", category: .processing)
            await refreshSpeakerReviews()
            return Self.speakerReviewMessage(for: error, detail: detail)
        }
    }

    /// Rewrites the stored transcript so it shows the confirmed name, or an anonymous speaker
    /// when the review is kept unknown. Returns the revision so a caller can roll back on failure.
    private func rewriteTranscript(
        for review: SpeakerReviewItem,
        naming participant: Participant?,
        store: CallStore
    ) async throws -> TranscriptRevision? {
        try await rewriteTranscript(
            callID: review.callID,
            store: store,
            renamingVoiceAt: review.speakerIndex,
            to: participant
        )
    }

    /// Rewrites a call's saved transcript.
    ///
    /// A voice is renamed when one is given, and every line the user assigned by hand is written
    /// afterwards either way. Passing no voice is how an assignment is applied on its own: the
    /// voice keeps the name the review gave it and only the moved lines change.
    private func rewriteTranscript(
        callID: CallID,
        store: CallStore,
        renamingVoiceAt speakerIndex: Int?,
        to participant: Participant?
    ) async throws -> TranscriptRevision? {
        guard let record = try await store.transcript(for: callID) else {
            throw SpeakerReviewError.transcriptUnavailable
        }
        let jsonURL = URL(filePath: record.jsonPath)
        let markdownURL = URL(filePath: record.markdownPath)
        let document = try JSONDecoder().decode(
            NormalizedTranscript.self,
            from: Data(contentsOf: jsonURL)
        )
        let named = document.segments.map { segment in
            guard let speakerIndex, segment.speakerIndex == speakerIndex,
                segment.source != .microphone
            else { return segment }
            return TranscriptSegment(
                startMs: segment.startMs,
                endMs: segment.endMs,
                text: segment.text,
                speakerIndex: segment.speakerIndex,
                source: segment.source,
                participantID: participant?.id,
                speakerName: participant?.name
            )
        }
        // The lines the user moved by hand are written last. Naming a mixed voice names the whole
        // voice, and without this it would also rename the lines that were already assigned to
        // somebody else, which is the one thing the assignment exists to prevent.
        let segments = CallStore.applying(
            overrides: (try? await store.speakerLineOverrides(callID: callID)) ?? [],
            to: named
        )
        let callParticipants = try await store.participants(for: callID)
        let updatedDocument = NormalizedTranscript(
            callId: document.callId,
            language: document.language,
            model: document.model,
            participants: callParticipants.map {
                ParticipantMetadata(id: $0.id.rawValue.uuidString, name: $0.name)
            },
            glossary: document.glossary,
            segments: segments
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let normalizedJSON = try encoder.encode(updatedDocument)
        let transcript = SpeechTranscript(language: document.language, segments: segments)
        let revision = try transcriptRevisionManager.replace(
            callID: callID,
            markdownURL: markdownURL,
            jsonURL: jsonURL,
            renderedMarkdown: TranscriptRenderer.markdown(
                transcript: transcript,
                participants: callParticipants,
                timestamps: settings.transcriptTimestamps
            ),
            normalizedJSON: normalizedJSON
        )
        try await store.saveTranscript(
            TranscriptRecord(
                callID: callID,
                language: document.language,
                model: document.model,
                text: transcript.text,
                markdownPath: record.markdownPath,
                jsonPath: record.jsonPath
            )
        )
        // The rewritten text owes a search index, and saving it queues that work instead of doing
        // it. Naming a voice is one of the passes that queues it, and nothing ran the queue before
        // the next launch: the call sat at "Indexing", and Retry and Separate again both refused
        // it, because a queued stage is neither complete nor failed.
        await processor?.processNext()
        return revision
    }

    /// Sends a decided speaker back to review and clears the name the transcript showed.
    /// A wrong mapping and a mapping decided without enough context both stay correctable.
    private func reopenSpeakerReview(_ review: SpeakerReviewItem) async -> String? {
        guard reviewingSpeakerIDs.insert(review.clusterID).inserted else {
            return "Speaker review is already running."
        }
        defer { reviewingSpeakerIDs.remove(review.clusterID) }
        guard let speakerStore else {
            let error = SpeakerReviewError.identityUnavailable
            report(error, context: "Speaker Reopen")
            return String(reflecting: error)
        }
        do {
            try await speakerStore.reopen(review)
            if let store {
                _ = try await rewriteTranscript(for: review, naming: nil, store: store)
            }
            await refreshSpeakerReviews()
            await refreshSpeakerReviewEvidence()
            if let store {
                try await refreshMetadata(from: store)
            }
            return nil
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            report(error, context: "Speaker Reopen", category: .processing)
            return Self.speakerReviewMessage(for: error, detail: detail)
        }
    }

    private func keepSpeakerReviewUnknown(_ review: SpeakerReviewItem) async -> String? {
        guard reviewingSpeakerIDs.insert(review.clusterID).inserted else { return "Speaker review is already running." }
        defer { reviewingSpeakerIDs.remove(review.clusterID) }
        guard let speakerStore else {
            let error = SpeakerReviewError.identityUnavailable
            report(error, context: "Speaker Keep Unknown")
            return String(reflecting: error)
        }
        do {
            try await speakerStore.keepUnknown(clusterID: review.clusterID)
            // The stored transcript must match the review, so clear the name it showed before.
            var revision: TranscriptRevision?
            if let store {
                revision = try await rewriteTranscript(for: review, naming: nil, store: store)
                revision = nil
            }
            await refreshSpeakerReviews()
            if let store {
                try await refreshMetadata(from: store)
                await finalizeReviewedCallIfReady(review.callID, store: store)
                recentCalls = try await store.recentCalls(limit: 5)
            }
            return nil
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            report(error, context: "Speaker Keep Unknown", category: .processing)
            return Self.speakerReviewMessage(for: error, detail: detail)
        }
    }

    /// A failed review must say what happened; a silent no-op looks like a broken button.
    private static func speakerReviewMessage(for error: any Error, detail: String) -> String {
        let reason = switch error {
        case CallStoreError.participantNotFound:
            "That person is no longer in the participant list. Pick them again, or add them in Participants."
        case CallStoreError.speakerClusterNotFound:
            "This speaker is no longer awaiting review. Close and reopen Review to see the current list."
        case SpeakerReviewError.participantUnavailable:
            "That person is no longer in the participant list. Pick someone else."
        case SpeakerReviewError.transcriptUnavailable:
            "The transcript for this call is missing. Restore it from Recovery, then try again."
        case SpeakerReviewError.identityUnavailable:
            "Voice profiles could not be opened. Unlock the login keychain, then retry."
        case let error as CocoaError where error.code == .fileReadNoSuchFile:
            "A transcript file is missing on disk. Restore it from Recovery, then try again."
        default:
            "Nothing was changed. The technical detail is in the copied diagnostics."
        }
        return reason + "\n\n" + detail
    }


    /// Repairs calls where one person was named on a fragment that does not sound like them.
    /// A fragment that does not match the learned voice returns to review once. The answer a
    /// person gives after that stands, so a confirmation is not undone at every launch.
    func reconcileSharedSpeakers() {
        Task { await reconcileSharedSpeakersNow() }
    }

    private func reconcileSharedSpeakersNow(announceWhenClean: Bool = true) async {
        guard let store, let speakerStore else {
            let summary = SpeakerReconcileSummary(
                finishedAt: Date.now,
                failure: "Voice profiles could not be opened."
            )
            lastSpeakerReconcile = summary
            Self.recordSpeakerReconcile(summary)
            report(SpeakerReviewError.identityUnavailable, context: "Speaker Reconcile")
            if announceWhenClean {
                announceProblem(
                    "Voice profiles could not be opened. Unlock the login keychain, then retry."
                )
            }
            return
        }
        do {
            let report = try await speakerStore.reconcileSharedSpeakers()
            for review in report.reopened {
                _ = try await rewriteTranscript(for: review, naming: nil, store: store)
            }
            voiceProfileSummaries = try await speakerStore.profileSummaries()
            await refreshSpeakerReviews()
            await refreshSpeakerReviewEvidence()
            try await refreshMetadata(from: store)
            let summary = SpeakerReconcileSummary(finishedAt: Date.now, report: report)
            lastSpeakerReconcile = summary
            Self.recordSpeakerReconcile(summary)
            if !report.reopened.isEmpty {
                recoveryMessage = "Returned \(report.reopened.count) speaker fragment"
                    + (report.reopened.count == 1 ? "" : "s")
                    + " that did not sound like the person named on it to Review."
            } else if announceWhenClean {
                recoveryMessage = "Every speaker name already matches the voice it was given."
            }
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            report(error, context: "Speaker Reconcile", category: .processing)
            let summary = SpeakerReconcileSummary(finishedAt: Date.now, failure: detail)
            lastSpeakerReconcile = summary
            Self.recordSpeakerReconcile(summary)
            announceProblem(Self.speakerReviewMessage(for: error, detail: detail))
        }
    }


    /// Keeps the last repair outcome readable from outside the app while the app cannot be
    /// opened, so a wrong result can be diagnosed instead of guessed.
    ///
    /// The line is written whenever the repair finishes, including when it could not run. It used
    /// to be written only on the path that succeeds with work to report, so a repair that failed,
    /// or that ran and found nothing, left the key absent. Anyone reading it from outside could not
    /// tell "ran and found nothing" from "never ran", which is the difference between a working app
    /// and a repair that has been silently broken since the last update.
    private static func recordSpeakerReconcile(_ summary: SpeakerReconcileSummary) {
        let stamp = ISO8601DateFormatter().string(from: summary.finishedAt)
        guard let failure = summary.failure else {
            let closest = summary.closestKeptSimilarity.map { String(format: "%.3f", $0) } ?? "none"
            preferences().set(
                stamp + " ok groups=\(summary.callsExamined)"
                    + " fragments=\(summary.voicesExamined)"
                    + " reopened=\(summary.returnedToReview) closestKept=\(closest)",
                forKey: "last-speaker-reconcile"
            )
            return
        }
        preferences().set(stamp + " failed: " + failure, forKey: "last-speaker-reconcile")
    }


    /// Rewrites the participant line of recent transcripts whose saved participants changed
    /// outside the usual save path, such as a merge done from a tool. Without this the file on
    /// disk keeps naming someone who is no longer a separate person.
    func refreshStaleTranscriptHeaders() {
        Task { await refreshStaleTranscriptHeadersNow(announceWhenClean: true) }
    }

    /// Writes back the transcript files whose row names a path that is no longer there.
    ///
    /// A call is transcribed into a working folder and the transcript is promoted to the
    /// recordings folder afterwards, with the row repointed at the promoted file. That folder is
    /// then removed, which is the point of promoting. Where the repointing did not happen the row
    /// went on naming the removed folder, and the surface said a call had a saved transcript that
    /// it could not open: the Recent row offered Copy and Open, and only Copy worked, because it
    /// falls back to the stored text.
    ///
    /// The text the database holds is the transcript, so the file is written again rather than
    /// reported as lost. A call that captured nothing but silence has almost no text and gets no
    /// file back: inventing one would put an empty transcript in the folder and, worse, make the
    /// call look transcribed.
    func restoreMissingTranscriptFiles() {
        Task { await restoreMissingTranscriptFilesNow(announceWhenClean: true) }
    }

    /// How many transcripts name a file that is not on disk. Shown in Recovery so the fix is
    /// visible before it is run and can be confirmed after.
    private(set) var missingTranscriptFileCount = 0

    /// How many transcript files hold nothing but a silence hallucination. Shown in Recovery for
    /// the same reason as the count above: it is the one repair that deletes, so what it would
    /// remove is visible before it is run rather than only reported after.
    private(set) var noSpeechTranscriptCount = 0

    /// Below this much text a call captured no speech worth a file. The shortest real transcript
    /// in the library is several thousand characters, and the silence captures hold a few dozen.
    static let minimumRestorableTranscriptCharacters = 200

    /// Whether a call's saved text holds nothing a file should be written for.
    ///
    /// Two things disqualify a call, and the second was found by reading the library. Length
    /// alone is not enough: a reader answers silence and noise with a loop, and a loop can run
    /// long. One call holds 694 characters of "VAT (VAT, VAT, VAT...)" across forty-two lines,
    /// which is comfortably past any length floor and is not speech. The validator that guards
    /// the normal capture path already recognises a transcript dominated by one repeated phrase,
    /// so the same judgement is used here rather than a second and weaker one.
    ///
    /// A call that fails either test gets no file. Writing one would put a hallucination in the
    /// recordings folder wearing the same name as a real transcript, which is worse than leaving
    /// the row as it is: the row already says the call has a transcript, and no file claims a
    /// reading of silence that nobody made.
    static func holdsNoSpeech(_ body: String, language: String) -> Bool {
        guard body.count >= minimumRestorableTranscriptCharacters else { return true }
        return TranscriptQualityValidator.isRepetitive(
            transcript(fromStoredText: body, language: language)
        )
    }


    private func restoreMissingTranscriptFilesNow(announceWhenClean: Bool = true) async {
        guard let store else { return }
        do {
            let records = try await store.transcriptFileRecords()
            var missing: [CallStore.TranscriptFileRecord] = []
            for record in records
            where !FileManager.default.fileExists(atPath: record.markdownPath) {
                missing.append(record)
            }
            missingTranscriptFileCount = missing.count
            guard !missing.isEmpty else {
                if announceWhenClean {
                    recoveryMessage = "Every saved transcript has its file on disk."
                }
                return
            }

            var restored = 0
            var empty = 0
            var failed = 0
            for record in missing {
                let outcome = await restoreTranscriptFile(for: record, store: store)
                switch outcome {
                case .writtenBack, .repointed: restored += 1
                case .noSpeech: empty += 1
                case .failed: failed += 1
                }
            }
            missingTranscriptFileCount = failed
            try await refreshMetadata(from: store)
            // Launch runs this repair without a word: it is housekeeping, and a sentence left in
            // the Diagnostics footnote at every start would be read as a result of something the
            // user did. A run that changed nothing and broke nothing says nothing. The Recovery
            // button asks for the report and always gets one.
            if Self.shouldReportRestore(
                restored: restored, failed: failed, announceWhenClean: announceWhenClean
            ) {
                recoveryMessage = Self.restoreSummary(restored: restored, empty: empty, failed: failed)
            }
        } catch {
            report(error, context: "Restore Transcript Files", category: .recovery)
            recoveryMessage = errorMessage ?? "The transcript files could not be checked."
        }
    }

    /// Writes back the transcript file for one call whose row names a file that is no longer
    /// there, and points the row at what was written.
    ///
    /// The saved text is the transcript, so a missing file is written again rather than reported
    /// as lost. The write goes through the promoter the normal path uses, which keeps three
    /// protections a second writer would have to remember: a file is never overwritten, an
    /// identical file under the same name is reused instead of duplicated, and a real collision
    /// takes a numbered name. A call holding too little text to be speech gets no file at all,
    /// because an empty transcript in the folder would make that call look transcribed.
    private func restoreTranscriptFile(
        for record: CallStore.TranscriptFileRecord,
        store: CallStore
    ) async -> TranscriptFileOutcome {
        let body = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Self.holdsNoSpeech(body, language: record.language) else { return .noSpeech }

        let root = URL(filePath: settings.outputDirectory, directoryHint: .isDirectory)
        let name = CallRecorderFolderNameFormatter.string(from: record.startedAt)
        let claimed = root.appending(path: name + ".md")
        let wasClaimed = FileManager.default.fileExists(atPath: claimed.path)
        let scratch = FileManager.default.temporaryDirectory
            .appending(path: name + "-" + UUID().uuidString + ".md")
        do {
            let participants = try await store.participants(for: record.callID)
            let markdown = TranscriptRenderer.markdown(
                transcript: Self.transcript(fromStoredText: body, language: record.language),
                participants: participants,
                timestamps: settings.transcriptTimestamps
            )
            try Data(markdown.utf8).write(to: scratch, options: .atomic)
            let destination = try TranscriptPromoter(outputRoot: root)
                .promote(source: scratch, baseName: name)
            try? FileManager.default.removeItem(at: scratch)
            try await store.updateTranscriptPath(
                callID: record.callID,
                markdownPath: destination.path
            )
            if wasClaimed && destination == claimed { return .repointed(destination) }
            return .writtenBack(destination)
        } catch {
            try? FileManager.default.removeItem(at: scratch)
            report(error, context: "Restore Transcript File", category: .recovery)
            return .failed
        }
    }

    /// Turns stored text back into the transcript the renderer expects.
    ///
    /// One segment per line, because the renderer joins segments with a blank line between them.
    /// Handing it the whole text as a single segment would collapse every paragraph into one,
    /// which is the difference between a transcript that reads and a wall of words.
    static func transcript(fromStoredText body: String, language: String) -> SpeechTranscript {
        let segments = body
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                TranscriptSegment(startMs: 0, endMs: 0, text: String(line))
            }
        return SpeechTranscript(language: language, segments: segments)
    }

    /// What the repair did, in the words the Recovery pane uses.
    static func restoreSummary(restored: Int, empty: Int, failed: Int) -> String {
        var parts: [String] = []
        if restored > 0 {
            parts.append(
                "Wrote back "
                    + String(restored)
                    + (restored == 1 ? " transcript file" : " transcript files")
                    + " from the database."
            )
        }
        if empty > 0 {
            parts.append(
                String(empty)
                    + (empty == 1 ? " call held" : " calls held")
                    + " no speech, so "
                    + (empty == 1 ? "it kept" : "they kept")
                    + " no file."
            )
        }
        if failed > 0 {
            parts.append(
                String(failed)
                    + (failed == 1 ? " file" : " files")
                    + " could not be written; the detail is in the diagnostics."
            )
        }
        return parts.isEmpty ? "No transcript file was missing." : parts.joined(separator: " ")
    }

    /// Whether a run of the transcript-file repair should leave a sentence behind.
    ///
    /// The repair runs at launch and from a button, and the two want opposite things. A button
    /// press is a question, so it always gets an answer, including "there was nothing to do". A
    /// launch is housekeeping nobody asked for: three rows holding no speech are found and refused
    /// on every start, and a sentence about them in the Diagnostics footnote would be read as the
    /// result of something the user did. A launch speaks only when it changed something or failed.
    static func shouldReportRestore(restored: Int, failed: Int, announceWhenClean: Bool) -> Bool {
        announceWhenClean || restored > 0 || failed > 0
    }

    /// How a pass over empty recordings went.
    struct NoSpeechCleanupOutcome {
        let examined: Int
        let removed: Int
        let failed: Int

        var didChange: Bool { removed > 0 }
    }

    /// Removes transcript files whose whole body is a silence hallucination.
    ///
    /// This is the one repair that deletes rather than rewrites, so its reasoning is written out.
    ///
    /// A reader does not answer silence with silence. It answers with the phrases it was trained to
    /// end videos with: "Thank you for watching.", "I hope you enjoyed this video.", "See you next
    /// time.", "1, 2, 3". Three files in this library hold nothing else, which was found by
    /// reading them rather than by a rule looking for them. Each is about 1.8 kilobytes, of which
    /// about 1.75 is the glossary header, and one of them attributes the hallucination to a
    /// named person: `**Dana Holt**: Thank you for watching.` A file like that is worse than no
    /// file. It claims a meeting happened, it names a person who did not speak, and it is the same
    /// size as a real transcript to anything that reads the folder.
    ///
    /// The app already decides a call like this gets no file at all: the same `holdsNoSpeech` test
    /// guards the write-back path, and its own comment says an empty transcript would make a call
    /// look transcribed. These three files predate that rule. Removing them puts the folder back in
    /// step with the rule the app already follows, and the row keeps its saved text, so Copy still
    /// works and Open says the truth about why there is nothing to open.
    ///
    /// Every file is copied into the Backups folder before it is removed, which is what makes this
    /// recoverable by hand, and the test it uses is not a new one: the length floor is two hundred
    /// characters against a shortest-real-transcript of several thousand, and a long text has to be
    /// dominated by one repeated phrase to qualify.
    func removeTranscriptsWithNoSpeech(dryRun: Bool = false) async -> NoSpeechCleanupOutcome? {
        guard let store else { return nil }
        do {
            let records = try await store.transcriptFileRecords()
            let empty = records.filter { record in
                guard FileManager.default.fileExists(atPath: record.markdownPath) else { return false }
                let body = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return TranscriptArtifacts.holdsOnlySilence(body)
            }
            noSpeechTranscriptCount = empty.count
            guard !empty.isEmpty else {
                return NoSpeechCleanupOutcome(examined: records.count, removed: 0, failed: 0)
            }
            guard !dryRun else {
                return NoSpeechCleanupOutcome(examined: records.count, removed: empty.count, failed: 0)
            }

            var backupDirectory: URL?
            if backupDirectory == nil { backupDirectory = try makeGlossaryRepairBackupDirectory() }
            guard let backupDirectory else {
                return NoSpeechCleanupOutcome(examined: records.count, removed: 0, failed: empty.count)
            }

            var removed = 0
            var failures: [String] = []
            for record in empty {
                do {
                    let target = backupDirectory
                        .appending(path: record.callID.rawValue.uuidString, directoryHint: .isDirectory)
                    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                    let source = URL(filePath: record.markdownPath)
                    let destination = target.appending(path: source.lastPathComponent)
                    if !FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.copyItem(at: source, to: destination)
                    }
                    // The stored text goes beside the file, so a hand repair has both halves of
                    // what the row said and what the folder held.
                    try Data(record.text.utf8)
                        .write(to: target.appending(path: "transcript-text.txt"))
                    try FileManager.default.removeItem(at: source)
                    removed += 1
                } catch {
                    failures.append("\(record.callID.rawValue.uuidString): \(error)")
                }
            }
            noSpeechTranscriptCount = failures.count
            if removed > 0 { try await refreshMetadata(from: store) }
            writeEmptyTranscriptReport(
                examined: records.count,
                removed: removed,
                failures: failures,
                directory: backupDirectory
            )
            return NoSpeechCleanupOutcome(
                examined: records.count,
                removed: removed,
                failed: failures.count
            )
        } catch {
            report(error, context: "Remove Empty Transcripts", category: .recovery)
            return nil
        }
    }

    /// The report for the one repair that deletes, so the list of what went is readable afterwards.
    private func writeEmptyTranscriptReport(
        examined: Int,
        removed: Int,
        failures: [String],
        directory: URL?
    ) {
        let summary = "examined \(examined), removed \(removed), failed \(failures.count)"
        Logger(subsystem: "local.callrecorder.app", category: "recovery")
            .notice("empty transcript cleanup: \(summary, privacy: .public)")
        // A different prefix from the command line's own line for the same pass, so two runs that
        // both wrote nothing are not read as one pass that did something twice.
        print("empty transcript cleanup report: \(summary)")
        for failure in failures { print("  failed: \(failure)") }
        guard let directory else { return }
        let body = ([
            "removed transcript files whose whole body was a silence hallucination",
            summary,
            "each file is in its call's folder under Backups, beside the text the row held",
            "",
        ] + failures.map { "failed: \($0)" }).joined(separator: "\n")
        try? Data(body.utf8).write(to: directory.appending(path: "empty-transcript-report.txt"))
    }

    private func refreshStaleTranscriptHeadersNow(announceWhenClean: Bool) async {
        guard let store else { return }
        do {
            var repaired = 0
            var stripped = 0
            var unreadable = 0
            let aliasToPreferred = try await glossaryAliasMap(store: store)
            for row in try await store.transcriptHeaderRows() {
                let markdownURL = URL(filePath: row.markdownPath)
                guard var markdown = try? String(contentsOf: markdownURL, encoding: .utf8) else {
                    unreadable += 1
                    continue
                }
                // A file an earlier version wrote carries a copy of the glossary at the top. The
                // terms are sent to the model, where they can still change what it hears; the
                // copy in a saved file is read only after the decode is over. Files whose
                // participant line already matches are reached here, which is the point: the
                // reason to drop the line applies to those files too.
                do {
                    if try transcriptRevisionManager.stripGlossaryLine(
                        callID: row.callID,
                        markdownURL: markdownURL,
                        contents: markdown
                    ) != nil {
                        markdown = try String(contentsOf: markdownURL, encoding: .utf8)
                        stripped += 1
                    }
                } catch {
                    report(error, context: "Glossary Line Removal", category: .recovery)
                    unreadable += 1
                    continue
                }
                guard let header = storedParticipantHeader(in: markdown) else { continue }
                // Compare names as a set: the order in the file does not matter, the names do.
                let shown = Set(
                    header.split(separator: ",").map { part in
                        part.trimmingCharacters(in: CharacterSet.whitespaces)
                    }.filter { name in name != "Not specified" }
                )
                guard shown != Set(row.names) else { continue }
                do {
                    _ = try await refreshTranscriptParticipants(
                        callID: row.callID,
                        store: store,
                        revisionManager: transcriptRevisionManager
                    )
                    repaired += 1
                } catch {
                    // Older calls can have no JSON metadata left. Their file can still be
                    // renamed with the glossary spellings, and one bad call must not stop the
                    // rest of the pass.
                    if await renameLegacyTranscript(
                        row: row, markdown: markdown, shown: shown,
                        aliases: aliasToPreferred, markdownURL: markdownURL
                    ) {
                        repaired += 1
                    } else {
                        unreadable += 1
                    }
                    continue
                }
            }
            var notes: [String] = []
            if repaired > 0 {
                notes.append(
                    "Updated the participant line on \(repaired) transcript"
                        + (repaired == 1 ? "." : "s.")
                )
            }
            if stripped > 0 {
                notes.append(
                    "Removed the glossary line from \(stripped) transcript"
                        + (stripped == 1 ? "." : "s.")
                )
            }
            if unreadable > 0 {
                notes.append("\(unreadable) older call(s) could not be read.")
            }
            if !notes.isEmpty {
                recoveryMessage = notes.joined(separator: " ")
            } else if announceWhenClean {
                recoveryMessage = "Every transcript already lists its saved participants."
            }
            try await refreshMetadata(from: store)
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            report(error, context: "Transcript Header Repair", category: .processing)
            announceProblem(errorMessage ?? detail)
        }
    }


    /// Every glossary spelling a person is known by, mapped to the spelling the app shows.
    private func glossaryAliasMap(store: CallStore) async throws -> [String: String] {
        var map: [String: String] = [:]
        for term in try await store.listGlossaryTerms() {
            for alias in term.aliases where map[alias] == nil { map[alias] = term.preferred }
        }
        return map
    }

    /// Renames a merged spelling inside a transcript that has no JSON metadata left, and keeps
    /// one backup of the file first. Returns true when the file changed.
    ///
    /// A name is compared with case and repeated spaces flattened out. Nothing else is allowed to
    /// differ, so two entries that fold together are the same person written twice.
    nonisolated static func foldedName(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private func renameLegacyTranscript(
        row: (callID: CallID, markdownPath: String, names: [String]),
        markdown: String,
        shown: Set<String>,
        aliases: [String: String],
        markdownURL: URL
    ) async -> Bool {
        var renames: [String: String] = [:]
        for name in shown.subtracting(Set(row.names)) {
            if let preferred = aliases[name], row.names.contains(preferred) {
                renames[name] = preferred
            }
        }
        // A name that differs from the saved one only in case or spacing is the same name, and the
        // saved spelling is the one every other surface shows. This pair has no alias to travel
        // by: the vocabulary holds "Acme", not the team label a call was named with, and one file
        // in the library reads "Acme Team" against a stored "Acme team". The match is safe
        // because nothing but case and surrounding space is allowed to differ, so it cannot put a
        // different person on the line.
        if renames.isEmpty {
            var byFoldedName: [String: String] = [:]
            for name in row.names where byFoldedName[Self.foldedName(name)] == nil {
                byFoldedName[Self.foldedName(name)] = name
            }
            for name in shown.subtracting(Set(row.names)) {
                if let preferred = byFoldedName[Self.foldedName(name)] {
                    renames[name] = preferred
                }
            }
        }
        guard
            !renames.isEmpty,
            let result = rewritingNames(in: markdown, renames: renames)
        else { return false }
        do {
            try transcriptRevisionManager.backupMarkdown(
                callID: row.callID, markdownURL: markdownURL, contents: markdown
            )
            try Data(result.markdown.utf8).write(to: markdownURL, options: .atomic)
            return true
        } catch {
            report(error, context: "Legacy Transcript Rename", category: .processing)
            return false
        }
    }

    private func resetVoiceProfileNow(for participantID: ParticipantID) async {
        guard let speakerStore else {
            report(SpeakerReviewError.identityUnavailable, context: "Voice Profile Reset")
            return
        }
        do {
            _ = try await speakerStore.resetProfile(participantID: participantID)
            voiceProfileSummaries = try await speakerStore.profileSummaries()
            recoveryMessage = "Voice profile moved to recoverable storage for 24 hours."
        } catch {
            report(error, context: "Voice Profile Reset", category: .recovery)
        }
    }

    private func restoreVoiceProfileNow(for participantID: ParticipantID) async {
        guard let speakerStore else {
            report(SpeakerReviewError.identityUnavailable, context: "Voice Profile Restore")
            return
        }
        do {
            _ = try await speakerStore.restoreProfile(participantID: participantID)
            voiceProfileSummaries = try await speakerStore.profileSummaries()
            recoveryMessage = "Voice profile restored."
        } catch {
            report(error, context: "Voice Profile Restore", category: .recovery)
        }
    }

    private func retryVoiceIdentityNow() async {
        guard let store else { return }
        // Reading the voiceprint key can raise a keychain prompt, and this runs from several
        // places: the screen-unlock observer, the speaker-review window opening, and the
        // refresh that window triggers. A layout review touches none of it. Guarding here as
        // well as at launch covers every one of those paths, not just the first.
        guard !Self.isPreviewMode else { return }
        do {
            let speakerStore = try await Task.detached {
                try await SpeakerStore.production(store: store)
            }.value
            self.speakerStore = speakerStore
            _ = try await speakerStore.purgeExpiredPending()
            _ = try await speakerStore.purgeExpiredProfileRecovery()
            _ = try await speakerStore.rematchUnresolvedReviews()
            try await refreshMetadata(from: store)
            voiceIdentityError = nil
            setVoiceIdentityState(.available)
            recoveryMessage = "Voice identity recovered."
            await finishCallsWaitingForVoiceIdentity()
        } catch {
            guard !Self.isDeclinedKeychainRead(error) else {
                // Answered with Cancel: the key stays where it is and the next attempt asks again.
                voiceIdentityError = nil
                setVoiceIdentityState(.waitingForPermission)
                recoveryMessage = "Voice profiles were not unlocked. Try again when you are ready."
                return
            }
            voiceIdentityError = DiagnosticsReporter.redacted(
                error: String(reflecting: error)
            )
            setVoiceIdentityState(.unavailable)
            report(error, context: "Voice Identity Retry", category: .processing)
        }
    }

    private func recoverLegacyReadyArtifacts(store: CallStore) async {
        let jobs: [ProcessingJob]
        do {
            jobs = try await store.processingJobs()
        } catch {
            report(error, context: "Recover Completed Artifacts", category: .recovery)
            return
        }
        // One call whose transcript file is gone used to end this pass for every call behind it:
        // the promotion threw, the loop stopped at that row, and the calls that were ready to
        // finish stayed unfinished at every launch. Five calls in this library sit in that state
        // -- their transcript file was moved or deleted by hand -- and the four oldest have no
        // copy left anywhere, so no later launch can finish them either. Each call is now finished
        // or left alone on its own, and the calls that cannot be finished are counted once.
        var unfinished: [CallID] = []
        for job in jobs where job.stage == .ready && job.executionState == .complete {
            do {
                guard
                    try await !store.hasUnresolvedSpeakerReviews(for: job.callID),
                    let call = try await store.call(id: job.callID),
                    Self.audioIsOnDisk(call)
                else { continue }
                try await promoteTranscript(for: job.callID, store: store)
                do {
                    _ = try await artifactRecovery.finalizeReadyCall(
                        job.callID,
                        store: store,
                        removingAudio: settings.removeAudioAfterTranscription
                    )
                } catch ArtifactRecoveryError.speakerReviewPending {
                    continue
                }
            } catch TranscriptPromotionError.sourceUnavailable {
                // The file this call would promote is not there. Nothing in this pass can bring it
                // back, and the call itself is unharmed: its text is in the library and its
                // recording is on disk. Only the copy in the output folder is missing.
                unfinished.append(job.callID)
            } catch {
                unfinished.append(job.callID)
                report(error, context: "Recover Completed Artifacts", category: .recovery)
            }
        }
        if !unfinished.isEmpty {
            Logger(subsystem: "local.callrecorder.app", category: "recovery")
                .notice(
                    """
                    \(unfinished.count, privacy: .public) completed call(s) have no transcript \
                    file to promote; the rest of the pass ran past them
                    """
                )
        }
    }

    private func finalizeReviewedCallIfReady(_ callID: CallID, store: CallStore) async {
        do {
            guard
                try await !store.hasUnresolvedSpeakerReviews(for: callID),
                let call = try await store.call(id: callID),
                call.status == .ready,
                Self.audioIsOnDisk(call)
            else { return }
            _ = try await artifactRecovery.finalizeReadyCall(
                callID,
                store: store,
                removingAudio: settings.removeAudioAfterTranscription
            )
            try await purgeExpiredArtifacts(store: store)
            recoverableArtifacts = try artifactRecovery.items()
        } catch {
            report(error, context: "Finalize Reviewed Call", category: .recovery)
        }
    }

    private func startSpeakerReviewRequestPolling() {
        guard speakerReviewRequestTask == nil else { return }
        speakerReviewRequestTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.processSpeakerReviewRequests()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func processSpeakerReviewRequests() async {
        guard let store else { return }
        // A request that names a range of lines is applied from the call store alone, so it does
        // not wait for the voice layer's key. A request that names a voice does, and while the key
        // is missing those stay pending: they are not claimed, so nothing is parked in the running
        // state with nothing to finish it, and the poll picks them up once the key is there.
        let claimableActions: [SpeakerReviewRequestAction]? =
            speakerStore == nil ? [.assignLines, .releaseLines] : nil
        do {
            while let request = try await store.claimNextSpeakerReviewRequest(
                actions: claimableActions
            ) {
                // A request that names a range of lines does not need the voice's review to be
                // open, and reopening one to reach it would put a voice back in the queue that the
                // user had already finished with.
                if request.action == .assignLines || request.action == .releaseLines {
                    let failure = await applySpeakerLineRequest(request)
                    if let failure {
                        try await store.failSpeakerReviewRequest(request.id, error: failure)
                    } else {
                        try await store.completeSpeakerReviewRequest(request.id)
                    }
                    continue
                }
                guard let speakerStore else {
                    // The claim above only hands back a voice request when the voice layer is
                    // present, so this is out of reach. Failing the request keeps a claim from
                    // being stranded if that ever stops being true.
                    try await store.failSpeakerReviewRequest(
                        request.id,
                        error: "Voice identity is not available yet."
                    )
                    continue
                }
                let failure = await applySpeakerReviewRequest(
                    request,
                    speakerStore: speakerStore
                )
                if let failure {
                    try await store.failSpeakerReviewRequest(request.id, error: failure)
                } else {
                    try await store.completeSpeakerReviewRequest(request.id)
                }
            }
        } catch {
            report(error, context: "MCP Speaker Review", category: .processing)
        }
    }

    /// Applies a mapping requested over MCP. A cluster that already has a decision is reopened
    /// first, so a wrong mapping can be corrected instead of failing as "no longer pending".
    private func applySpeakerReviewRequest(
        _ request: SpeakerReviewRequest,
        speakerStore: SpeakerStore
    ) async -> String? {
        guard let clusterID = request.clusterID else {
            return "A voice is required to name a speaker."
        }
        if let review = try? await speakerStore.unresolvedReviews(limit: 500).first(
            where: { $0.clusterID == clusterID }
        ) {
            return await applySpeakerReviewRequest(request, review: review)
        }
        guard let stored = try? await speakerStore.review(clusterID: clusterID) else {
            return "Speaker review is no longer available."
        }
        do {
            try await speakerStore.reopen(stored)
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            report(error, context: "Speaker Reopen", category: .processing)
            return Self.speakerReviewMessage(for: error, detail: detail)
        }
        guard let reopened = try? await speakerStore.unresolvedReviews(limit: 500).first(
            where: { $0.clusterID == clusterID }
        ) else {
            return "Speaker review could not be reopened."
        }
        return await applySpeakerReviewRequest(request, review: reopened)
    }

    private func applySpeakerReviewRequest(
        _ request: SpeakerReviewRequest,
        review: SpeakerReviewItem
    ) async -> String? {
        switch request.action {
        case .confirm:
            guard let participantID = request.participantID else {
                return "A participant is required to confirm a speaker."
            }
            return await confirmSpeakerReview(review, participantID: participantID)
        case .keepUnknown:
            return await keepSpeakerReviewUnknown(review)
        case .reopen:
            return await reopenSpeakerReview(review)
        case .assignLines, .releaseLines:
            // A range request names lines, not the voice, so it never needed the voice's review to
            // be open. It is handled ahead of this path for exactly that reason.
            return nil
        }
    }

    /// Applies a line request, which names a range rather than a voice.
    ///
    /// Separated from the voice path because the two do not share a precondition: naming a voice
    /// requires the review to be open, and moving lines does not. The cluster is read only to find
    /// the call the range belongs to.
    private func applySpeakerLineRequest(
        _ request: SpeakerReviewRequest
    ) async -> String? {
        guard let store, let range = request.lineRange else {
            return "A start and an end are required to move lines."
        }
        guard let callID = request.callID else {
            return "The call for these lines is no longer available."
        }
        do {
            switch request.action {
            case .assignLines:
                guard let participantID = request.participantID else {
                    return "A participant is required to assign lines."
                }
                try await store.saveSpeakerLineOverride(
                    callID: callID,
                    startMs: range.lowerBound,
                    endMs: range.upperBound,
                    participantID: participantID
                )
            case .releaseLines:
                try await store.removeSpeakerLineOverride(
                    callID: callID,
                    startMs: range.lowerBound,
                    endMs: range.upperBound
                )
            default:
                return nil
            }
            try await applyLineOverrides(callID: callID, store: store)
            return nil
        } catch {
            let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
            report(error, context: "MCP Speaker Lines", category: .processing)
            return Self.speakerReviewMessage(for: error, detail: detail)
        }
    }

    private func saveSettings() {
        // A render reads the real preferences so it can show the real pane. It must not be able to
        // change them, so every write is refused in preview mode.
        guard !Self.isPreviewMode else { return }
        guard let data = try? JSONEncoder().encode(settings) else { return }
        defaults.set(data, forKey: Self.settingsKey)
    }

    private func updateStartAtLogin() {
        guard !Self.isPreviewMode else { return }
        do {
            let status = SMAppService.mainApp.status
            if startAtLoginEnabled, status != .enabled, status != .requiresApproval {
                try SMAppService.mainApp.register()
            } else if !startAtLoginEnabled, status == .enabled || status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
            defaults.set(startAtLoginEnabled, forKey: Self.startAtLoginKey)
            defaults.set(
                String(describing: SMAppService.mainApp.status),
                forKey: "start-at-login-status"
            )
        } catch {
            report(error, context: "Start at Login")
        }
    }
    private func promoteTranscript(for callID: CallID, store: CallStore) async throws {
        guard
            let call = try await store.call(id: callID),
            let transcript = try await store.transcript(for: callID)
        else {
            throw BackgroundProcessingError.transcriptUnavailable
        }
        let source = URL(filePath: transcript.markdownPath)
        let outputRoot = URL(filePath: settings.outputDirectory, directoryHint: .isDirectory)
        let baseName = CallRecorderFolderNameFormatter.string(from: call.startedAt)
        let destination = try TranscriptPromoter(outputRoot: outputRoot)
            .promote(source: source, baseName: baseName)
        var metadataSource = URL(filePath: transcript.jsonPath)
        if
            !FileManager.default.fileExists(atPath: metadataSource.path),
            let recovered = try artifactRecovery.items().first(where: { $0.callID == callID })
        {
            metadataSource = recovered.payloadDirectory.appending(path: "transcript.json")
        }
        guard FileManager.default.fileExists(atPath: metadataSource.path) else {
            let needsReview = try await speakerStore?.unresolvedReviews().contains {
                $0.callID == callID
            } ?? false
            if needsReview { throw BackgroundProcessingError.transcriptUnavailable }
            if destination != source.standardizedFileURL {
                try await store.updateTranscriptPath(
                    callID: callID,
                    markdownPath: destination.path
                )
            }
            return
        }
        let metadata = try TranscriptPromoter(
            outputRoot: applicationDirectory.appending(
                path: "Transcript Metadata",
                directoryHint: .isDirectory
            )
        ).preserveMetadata(source: metadataSource, callID: callID)
        try await store.updateTranscriptPaths(
            callID: callID,
            markdownPath: destination.path,
            jsonPath: metadata.path
        )
    }

    private func report(
        _ error: any Error,
        context: String,
        category: DiagnosticsReporter.Category = .processing
    ) {
        let detail = DiagnosticsReporter.redacted(error: String(reflecting: error))
        let diagnostics = DiagnosticsReporter.record(
            error,
            context: context,
            state: String(describing: recorderState.phase),
            category: category
        )
        if !Self.isPreviewMode {
            defaults.set(diagnostics, forKey: "last-error")
        }
        errorDetails = diagnostics
        errorMessage = detail
    }

    private func handleBackgroundStateChange(_ state: BackgroundFinalizationState) {
        backgroundState = state
        let newSuccesses = state.successes.filter {
            !backgroundCompletedCallIDs.contains($0.callID)
        }
        backgroundCompletedCallIDs.formUnion(newSuccesses.map(\.callID))
        if !newSuccesses.isEmpty {
            Task {
                await refreshMetadata()
                await processor?.processNext()
            }
        }
        let currentFailureIDs = Set(state.failures.map(\.job.callID))
        for failure in state.failures
        where !backgroundDiagnosedFailures.contains(failure.job.callID) {
            report(
                BackgroundFinalizationError(message: failure.message),
                context: "Background Save",
                category: .capture
            )
        }
        backgroundDiagnosedFailures = currentFailureIDs
    }
}

enum SpeakerReviewError: LocalizedError {
    case identityUnavailable
    case participantUnavailable
    case transcriptUnavailable

    var errorDescription: String? {
        switch self {
        case .identityUnavailable: "Voice profiles cannot be opened. Unlock the login keychain and retry in Review."
        case .participantUnavailable: "This participant no longer exists. Choose another participant."
        case .transcriptUnavailable: "The transcript is missing. Restore it from Recovery before confirming speakers."
        }
    }
}

enum BackgroundProcessingError: LocalizedError {
    case appUnavailable
    case pipelineUnavailable
    case audioUnavailable
    case modelUnavailable
    case indexerUnavailable
    case transcriptUnavailable
    case unexpectedStage(ProcessingStage)

    var errorDescription: String? {
        switch self {
        case .appUnavailable: "The app stopped before processing could continue."
        case .pipelineUnavailable: "The local processing pipeline is unavailable."
        case .audioUnavailable: "The source audio is missing."
        case .modelUnavailable:
            "No speech reader is ready. Install the local model and its runtime, or set a remote "
                + "endpoint, in Settings, Models, Speech reader."
        case .indexerUnavailable: "The local transcript indexer is unavailable."
        case .transcriptUnavailable: "The completed transcript file is missing."
        case let .unexpectedStage(stage): "The processor cannot execute stage \(stage.rawValue)."
        }
    }
}

/// Tiny main-actor capture command queue: operations submitted while a capture
/// transition is awaiting run afterward, in submission order, via Task chaining.
/// The state guards inside each operation remain the final authority.
/// ponytail: single global queue; per-mode queues only if contention ever matters.
struct CaptureCommandQueue {
    private var tail: Task<Void, Never>?

    mutating func enqueue(
        _ operation: @escaping @MainActor () async -> Void
    ) -> Task<Void, Never> {
        let previous = tail
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tail = task
        return task
    }
}

/// The recording and grace a queued automatic stop was scheduled for.
struct AutomaticStopRequest: Equatable, Sendable {
    let sessionID: SessionID
    let generation: Int
}
