import AVFoundation
import CoreAudio
import CoreMedia
import Foundation
import IOKit.pwr_mgt
import OSLog
import ScreenCaptureKit

struct CapturedAudioSource: Codable, Equatable, Sendable {
    let fileURL: URL
    let firstPresentationSeconds: Double
    let durationSeconds: Double
    /// Samples the encoder could not take in time, when there were any.
    ///
    /// Optional so a manifest written before this was counted still reads. A drop is a few
    /// milliseconds of audio and the recording carries on: the number is here to say whether a
    /// call lost anything, which is otherwise invisible.
    var droppedSamples: Int? = nil
}

struct CaptureSourcePaths: Equatable, Sendable {
    let system: URL
    let microphone: URL
}

struct CaptureSegment: Codable, Equatable, Sendable {
    let index: Int
    let system: CapturedAudioSource?
    let microphone: CapturedAudioSource?

    init(index: Int, fileURL: URL) {
        self.index = index
        system = CapturedAudioSource(
            fileURL: fileURL,
            firstPresentationSeconds: 0,
            durationSeconds: 0
        )
        microphone = nil
    }

    init(
        index: Int,
        system: CapturedAudioSource?,
        microphone: CapturedAudioSource?
    ) throws {
        guard system != nil || microphone != nil else { throw AudioCaptureError.noAudio }
        self.index = index
        self.system = system
        self.microphone = microphone
    }

    static func paths(in directory: URL, index: Int) -> CaptureSourcePaths {
        let suffix = String(format: "%03d", index)
        return CaptureSourcePaths(
            system: directory.appending(path: "system-\(suffix).m4a"),
            microphone: directory.appending(path: "microphone-\(suffix).m4a")
        )
    }

    var hasRecoverableAudio: Bool { system != nil || microphone != nil }

    var fileURL: URL {
        if let system { return system.fileURL }
        if let microphone { return microphone.fileURL }
        preconditionFailure("CaptureSegment requires at least one audio source")
    }
}

struct AudioInputDevice: Equatable, Identifiable, Sendable {
    let id: String
    let name: String
}

struct MicrophoneCapturePlan: Equatable, Sendable {
    let capturesMicrophone: Bool
    /// `nil` deliberately asks ScreenCaptureKit to follow the system-default microphone.
    let deviceID: String?
}

enum AudioCaptureError: Error {
    case alreadyCapturing
    case notCapturing
    case noDisplay
    case noMicrophone
    case microphoneSilent
    case noAudio
}

/// What each refusal says where a person reads it.
///
/// A Swift error with no description reaches the popover as "The operation couldn't be completed",
/// which names neither the cause nor what to do about it. Each case here is one sentence a person
/// can act on.
extension AudioCaptureError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .alreadyCapturing:
            "A recording is already running."
        case .notCapturing:
            "No recording is running."
        case .noDisplay:
            "No display was found to capture the call's audio through, so the recording did not "
                + "start. A screen that is asleep answers this way; wake it and try again."
        case .noMicrophone:
            "No microphone is connected. Turn on Settings, General, Record when there is no "
                + "microphone to record the other side without one."
        case .microphoneSilent:
            "No audio arrived from the selected microphone. Check microphone permission, "
                + "reconnect your headset, or choose a microphone in Settings, then try again."
        case .noAudio:
            "The capture produced no audio."
        }
    }
}

@MainActor
final class AudioCaptureSession {
    nonisolated private static let builtInMicrophoneID = "BuiltInMicrophoneDevice"

    /// How many times a start looks for a display, and how long it waits between the looks.
    ///
    /// A screen that is waking answers within a few seconds, and a Mac that has no display at all
    /// answers nothing however long the app waits: six looks a second apart tell the two states
    /// apart in a few seconds, which is short enough to sit inside a recording start.
    nonisolated static let displayLookAttempts = 6
    nonisolated static let displayLookPause: Duration = .seconds(1)

    /// Looks for a shareable display, asking the screen to come back when there is none.
    ///
    /// ScreenCaptureKit answers with an empty display list while the screen is asleep or off, and
    /// the capture was refused on the first empty answer: the 2026-09-28 17:04 recording never
    /// started for that reason, and the call it was for was not recorded. The screen is asked back
    /// between the looks, because nothing else brings a sleeping display back, and the last answer
    /// is returned either way so the caller reports what it saw rather than what it hoped for.
    ///
    /// The content is whatever the caller reads a display out of, and the two closures that answer
    /// it are injected, so the loop can be checked without a Mac whose screen sleeps.
    nonisolated static func waitingForADisplay<Content>(
        attempts: Int = AudioCaptureSession.displayLookAttempts,
        pause: Duration = AudioCaptureSession.displayLookPause,
        look: @Sendable () async throws -> Content,
        hasDisplay: @Sendable (Content) -> Bool,
        wake: @Sendable () -> IOPMAssertionID? = DisplayWake.declareUserActivity,
        release: @Sendable (IOPMAssertionID?) -> Void = DisplayWake.release,
        sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async throws -> Content {
        var content = try await look()
        var lookNumber = 1
        while !hasDisplay(content), lookNumber < max(1, attempts) {
            // Held for the pause and released after it, so the screen has the second it needs to
            // come back and the app leaves no assertion behind when it does not.
            let declaration = wake()
            try await sleep(pause)
            release(declaration)
            content = try await look()
            lookNumber += 1
        }
        return content
    }

    /// The choice that follows the microphone macOS is set to use.
    ///
    /// A saved choice is a device identifier. That is right for "always record on the built-in
    /// microphone" and wrong for "record on whatever I have selected in the system", because that
    /// decision belongs to whoever picks up the headset before the call. This identifier is not a
    /// device: it is the instruction to ask the system when a recording starts, and it is spelled
    /// like the built-in microphone's so the two can sit in one menu.
    nonisolated static let systemMicrophoneID = "SystemDefaultMicrophoneDevice"

    private struct ActiveCapture {
        let stream: SCStream
        let router: AudioCaptureRouter
        let index: Int
    }

    /// A capture with no writers behind it, kept only to measure the microphone.
    private struct ActiveMonitor {
        let stream: SCStream
        let router: MicrophoneMeteringRouter
    }

    private var activeCapture: ActiveCapture?
    private var activeMonitor: ActiveMonitor?

    /// Whether a monitoring capture is running.
    var isMonitoring: Bool { activeMonitor != nil }

    /// Whether a recording's capture is open right now.
    ///
    /// The recorder's phase says a call is being recorded; this says audio is actually arriving.
    /// The two differ for the moment between the two, and in a layout render, where the phase is
    /// replayed without a capture. The popover's monitor reads this so a state nobody measured
    /// reads as unchecked instead of broken.
    var isCapturing: Bool { activeCapture != nil }

    /// Whether a track of the running capture has stopped writing, and why.
    ///
    /// A track that fails after it started is invisible to a level meter, because the stream keeps
    /// delivering buffers while nothing reaches the file. The popover names it instead of drawing a
    /// bar that answers for audio nobody will hear later.
    var capturingTrackFailure: String? {
        guard let activeCapture else { return nil }
        return activeCapture.router.systemTrackFailure
            ?? activeCapture.router.microphoneTrackFailure
    }

    /// What the capture hears, read by the model while a recording runs.
    ///
    /// One meter for the session rather than one per segment: the segments are one recording, and a
    /// rail that reads it does not care which file the audio is being written to.
    let levels = AudioLevelMeter()

    /// What the microphone track alone is delivering, read by the Settings level row.
    ///
    /// The meter above answers "has the call gone quiet", which either side can answer. This one
    /// answers "is the microphone hearing the person in front of it", which is the question the
    /// level row is there for.
    let microphoneLevels = AudioLevelMeter()

    /// What the system track alone is delivering, read by the popover's audio monitor.
    ///
    /// The meter above answers "has the call gone quiet", which either side can answer, so a
    /// microphone in a room with nobody talking holds it up and a system tap delivering nothing is
    /// invisible in it. This one is fed by the system output only, which is what makes the
    /// difference visible while the call is still running.
    let systemLevels = AudioLevelMeter()

    static func availableMicrophones() -> [AudioInputDevice] {
        captureDevices().map {
            AudioInputDevice(id: $0.uniqueID, name: $0.localizedName)
        }
    }

    nonisolated static func resolvedMicrophoneID(
        availableIDs: [String],
        selectedID: String?,
        systemDefaultID: String? = nil
    ) -> String? {
        // An explicit available choice wins. An unset, system-default, or stale choice follows
        // Core Audio first; only when that answer is unavailable does the display helper fall back
        // to the built-in/first device. Capture itself uses `microphoneCapturePlan`, because
        // ScreenCaptureKit can follow the system route directly without pinning a discovery result.
        if let selectedID,
            selectedID != systemMicrophoneID,
            availableIDs.contains(selectedID) { return selectedID }
        if let systemDefaultID, availableIDs.contains(systemDefaultID) { return systemDefaultID }
        if availableIDs.contains(builtInMicrophoneID) { return builtInMicrophoneID }
        return availableIDs.first
    }

    /// How ScreenCaptureKit should route microphone audio for this recording.
    ///
    /// Its API follows the system default when `microphoneCaptureDeviceID` is nil. That matters on
    /// a Mac mini: an unset preference used to pick the first discovery result, which can be an
    /// inactive Continuity or Bluetooth input rather than the AirPods selected in macOS.
    nonisolated static func microphoneCapturePlan(
        availableIDs: [String],
        selectedID: String?,
        systemDefaultID: String?
    ) -> MicrophoneCapturePlan {
        let hasInput = !availableIDs.isEmpty || systemDefaultID != nil
        guard hasInput else {
            return MicrophoneCapturePlan(capturesMicrophone: false, deviceID: nil)
        }
        if let selectedID,
            selectedID != systemMicrophoneID,
            availableIDs.contains(selectedID) {
            return MicrophoneCapturePlan(capturesMicrophone: true, deviceID: selectedID)
        }
        return MicrophoneCapturePlan(capturesMicrophone: true, deviceID: nil)
    }

    /// The identifier of the microphone macOS is set to use, in the form the device list uses.
    ///
    /// The system's choice is a Core Audio device, and the device list this app records from is
    /// built from AVCaptureDevice. The Core Audio device's UID is the identifier both of them
    /// answer to, which was measured on this machine: the default input device reports
    /// 34-0E-22-81-A2-53:input, and the capture device with that identifier is the same headset.
    nonisolated static func systemDefaultMicrophoneID() -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(0)
        var deviceSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &deviceSize,
                &device
            ) == noErr,
            device != kAudioObjectUnknown
        else { return nil }

        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uid: CFString?
        var uidSize = UInt32(MemoryLayout<CFString?>.size)
        let read = withUnsafeMutablePointer(to: &uid) { pointer in
            AudioObjectGetPropertyData(
                device,
                &uidAddress,
                0,
                nil,
                &uidSize,
                UnsafeMutableRawPointer(pointer)
            )
        }
        guard read == noErr, let uid else { return nil }
        return uid as String
    }

    /// The Core Audio device behind a device-list identifier, or nil when it is not there.
    ///
    /// The two lists agree on the identifier: the menu is built from AVCaptureDevice, and the
    /// microphone a level check opens is a Core Audio device, and both answer to the same UID. A
    /// device that has been unplugged since it was chosen answers nil, and the caller then follows
    /// the system's own choice rather than opening nothing.
    nonisolated static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var byteCount: UInt32 = 0
        guard
            AudioObjectGetPropertyDataSize(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                0,
                nil,
                &byteCount
            ) == noErr
        else { return nil }
        var devices = [AudioDeviceID](
            repeating: kAudioObjectUnknown,
            count: Int(byteCount) / MemoryLayout<AudioDeviceID>.size
        )
        guard !devices.isEmpty else { return nil }
        guard
            devices.withUnsafeMutableBufferPointer({ buffer in
                guard let base = buffer.baseAddress else { return OSStatus(-50) }
                return AudioObjectGetPropertyData(
                    AudioObjectID(kAudioObjectSystemObject),
                    &address,
                    0,
                    nil,
                    &byteCount,
                    base
                )
            }) == noErr
        else { return nil }

        var uidAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        for device in devices {
            var value: CFString?
            var valueSize = UInt32(MemoryLayout<CFString?>.size)
            let read = withUnsafeMutablePointer(to: &value) { pointer in
                AudioObjectGetPropertyData(
                    device,
                    &uidAddress,
                    0,
                    nil,
                    &valueSize,
                    UnsafeMutableRawPointer(pointer)
                )
            }
            if read == noErr, let value, value as String == uid { return device }
        }
        return nil
    }

    /// What the system choice is called in the menu, naming the device it points at today.
    ///
    /// Without the name the choice says nothing a person can check: the point of following the
    /// system is lost if the row does not say which microphone that currently is.
    nonisolated static func systemChoiceName(
        systemDefaultID: String?,
        devices: [AudioInputDevice]
    ) -> String {
        guard let systemDefaultID, let device = devices.first(where: { $0.id == systemDefaultID })
        else { return "System default" }
        return "System (" + device.name + ")"
    }

    /// The choices a microphone menu offers: the system's own first, then every device.
    ///
    /// The first choice is not a device but the instruction to follow the system, named for the
    /// device it points at today so a person can see what following the system means before
    /// choosing it. Each device after it is a pin: that one, and nothing else.
    nonisolated static func microphoneChoices(
        systemDefaultID: String?,
        devices: [AudioInputDevice]
    ) -> [AudioInputDevice] {
        [
            AudioInputDevice(
                id: systemMicrophoneID,
                name: systemChoiceName(systemDefaultID: systemDefaultID, devices: devices)
            )
        ] + devices
    }

    /// The built-in microphone is a fixed device identifier, so it can be named plainly.
    nonisolated static func displayName(for device: AudioInputDevice) -> String {
        device.id == builtInMicrophoneID ? "\(device.name) (Built-in)" : device.name
    }

    /// Bluetooth headsets switch to a low-quality call mode, so the settings screen warns
    /// when one is selected instead of letting the recording quality drop quietly.
    nonisolated static func isBluetooth(_ device: AudioInputDevice) -> Bool {
        let name = device.name.lowercased()
        let markers = ["airpods", "bluetooth", "beats", "buds", "headset", "wh-", "wf-"]
        return markers.contains { name.contains($0) }
    }

    nonisolated static func isAlreadyStoppedError(_ error: any Error) -> Bool {
        let cocoaError = error as NSError
        return cocoaError.domain == SCStreamErrorDomain && cocoaError.code == -3_808
    }

    nonisolated static func isScreenRecordingPermissionDeniedError(_ error: any Error) -> Bool {
        let cocoaError = error as NSError
        return cocoaError.domain == SCStreamErrorDomain && cocoaError.code == -3_801
    }

    /// The microphone a segment records from, or nothing when the Mac has no audio input.
    ///
    /// A Mac mini can legitimately have no input at all. ScreenCaptureKit records the call's system
    /// audio on its own, so a missing microphone is one source fewer rather than a broken
    /// recording. `allowsMissingMicrophone` is the setting that asks for the older refusal, and it
    /// is the only thing that turns an absent device into an error.
    nonisolated static func chosenMicrophoneID(
        availableIDs: [String],
        selectedID: String?,
        systemDefaultID: String? = nil,
        allowsMissingMicrophone: Bool
    ) throws -> String? {
        let resolvedID = resolvedMicrophoneID(
            availableIDs: availableIDs,
            selectedID: selectedID,
            systemDefaultID: systemDefaultID
        )
        guard resolvedID == nil else { return resolvedID }
        guard allowsMissingMicrophone else { throw AudioCaptureError.noMicrophone }
        return nil
    }

    private static func captureDevices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        ).devices
    }

    /// A stream configured the way every capture this app makes is configured.
    ///
    /// A recording and the Settings check differ in what is behind the stream — two writers here,
    /// two meters there — and in nothing else, which is the point: a check that set up its own
    /// capture could hear something a recording does not, and the one thing the level row must not
    /// do is disagree with the recording it is a preview of.
    private static func audioStream(
        content: SCShareableContent,
        microphoneDeviceID: String?,
        allowsMissingMicrophone: Bool
    ) throws -> (stream: SCStream, microphone: MicrophoneCapturePlan) {
        guard let display = content.displays.first else { throw AudioCaptureError.noDisplay }
        let ownApplication = content.applications.filter {
            $0.processID == ProcessInfo.processInfo.processIdentifier
        }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: ownApplication,
            exceptingWindows: []
        )
        let configuration = SCStreamConfiguration()
        configuration.width = 2
        configuration.height = 2
        configuration.minimumFrameInterval = CMTime(seconds: 1, preferredTimescale: 1)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = true
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        // The microphone is optional when the caller allows it: ScreenCaptureKit records the
        // call's system audio on its own. If an input appears later, the next segment resolves it
        // again and includes it automatically, so a headset plugged in mid-call is picked up.
        let microphonePlan = Self.microphoneCapturePlan(
            availableIDs: Self.captureDevices().map(\.uniqueID),
            selectedID: microphoneDeviceID,
            systemDefaultID: Self.systemDefaultMicrophoneID()
        )
        guard microphonePlan.capturesMicrophone || allowsMissingMicrophone else {
            throw AudioCaptureError.noMicrophone
        }
        configuration.captureMicrophone = microphonePlan.capturesMicrophone
        configuration.microphoneCaptureDeviceID = microphonePlan.deviceID
        return (SCStream(filter: filter, configuration: configuration, delegate: nil), microphonePlan)
    }

    func startSegment(
        directory: URL,
        index: Int,
        microphoneDeviceID: String?,
        allowsMissingMicrophone: Bool
    ) async throws -> CaptureSourcePaths {
        guard activeCapture == nil, activeMonitor == nil else {
            throw AudioCaptureError.alreadyCapturing
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let paths = CaptureSegment.paths(in: directory, index: index)
        // Silence is measured from the moment this segment delivers audio, so a pause does not
        // count as quiet.
        levels.reset()
        // The level row reads this one, and a reading from the segment before the pause is not a
        // reading of this one.
        microphoneLevels.reset()
        // The popover's system row reads this one, and the track it describes has not started.
        systemLevels.reset()

        let content = try await Self.waitingForADisplay(
            look: { try await SCShareableContent.currentProcess },
            hasDisplay: { !$0.displays.isEmpty }
        )
        let (stream, microphonePlan) = try Self.audioStream(
            content: content,
            microphoneDeviceID: microphoneDeviceID,
            allowsMissingMicrophone: allowsMissingMicrophone
        )
        let router = AudioCaptureRouter(
            paths: paths,
            levels: levels,
            microphoneLevels: microphoneLevels,
            systemLevels: systemLevels
        )
        try stream.addStreamOutput(
            router,
            type: .audio,
            sampleHandlerQueue: router.systemQueue
        )
        if microphonePlan.capturesMicrophone {
            try stream.addStreamOutput(
                router,
                type: .microphone,
                sampleHandlerQueue: router.microphoneQueue
            )
        }
        var streamStarted = false
        do {
            try await stream.startCapture()
            streamStarted = true
            if microphonePlan.capturesMicrophone {
                guard await router.waitForMicrophoneSample(timeout: .seconds(5)) else {
                    throw AudioCaptureError.microphoneSilent
                }
            }
            activeCapture = ActiveCapture(
                stream: stream,
                router: router,
                index: index
            )
            return paths
        } catch {
            if streamStarted {
                nonisolated(unsafe) let stream = stream
                await Self.stopFailedStart(
                    { completion in stream.stopCapture(completionHandler: completion) },
                    cancel: { router.cancel() },
                    within: Self.stopTimeoutSeconds
                )
            } else {
                router.cancel()
            }
            throw error
        }
    }

    func finishSegment() async throws -> CaptureSegment {
        guard let activeCapture else { throw AudioCaptureError.notCapturing }
        defer { self.activeCapture = nil }
        try await Self.stop(activeCapture.stream, within: Self.stopTimeoutSeconds)
        return try await activeCapture.router.finish(index: activeCapture.index)
    }

    /// Measures microphone and system audio for the pre-call check.
    ///
    /// Nothing is written: no audio file, no database row, no call. It is the same stream a
    /// recording makes, with a meter where the writers would be, so what the row shows during a
    /// check is what a recording will show -- same device choice, same permission, same meter.
    ///
    /// It used to be an AVAudioEngine, and that is why this exists: naming a device on the
    /// engine's input unit stopped it delivering buffers altogether, measured on 2026-10-08 --
    /// fifteen buffers in two seconds with no device named, none at all with the chosen one.
    /// A check pointed at the microphone a recording would use showed a dead bar while the
    /// recording itself worked, which is worse than having no check.
    func startMonitoring(microphoneDeviceID: String?) async throws {
        guard activeCapture == nil, activeMonitor == nil else {
            throw AudioCaptureError.alreadyCapturing
        }
        levels.reset()
        microphoneLevels.reset()
        systemLevels.reset()
        let content = try await Self.waitingForADisplay(
            look: { try await SCShareableContent.currentProcess },
            hasDisplay: { !$0.displays.isEmpty }
        )
        let (stream, microphonePlan) = try Self.audioStream(
            content: content,
            microphoneDeviceID: microphoneDeviceID,
            allowsMissingMicrophone: false
        )
        guard microphonePlan.capturesMicrophone else { throw AudioCaptureError.noMicrophone }
        let router = MicrophoneMeteringRouter(
            microphone: microphoneLevels,
            system: systemLevels
        )
        try stream.addStreamOutput(router, type: .microphone, sampleHandlerQueue: router.queue)
        // The check draws both tracks now, so it asks the stream for the system audio as well. A
        // check is the moment before a call, and "will the other side be captured" is exactly the
        // question the popover's monitor exists to answer.
        try stream.addStreamOutput(router, type: .audio, sampleHandlerQueue: router.systemQueue)
        try await stream.startCapture()
        activeMonitor = ActiveMonitor(stream: stream, router: router)
    }

    /// Ends a monitoring capture and leaves the microphone to the audio system.
    func finishMonitoring() async {
        guard let activeMonitor else { return }
        self.activeMonitor = nil
        try? await Self.stop(activeMonitor.stream, within: Self.stopTimeoutSeconds)
    }

    /// How long the stop of a capture stream may take before the segment is closed without it.
    ///
    /// A normal stop answers in well under a second. A stop that never answers holds the two audio
    /// writers open, and a writer that is never finished leaves an m4a with no index at all: the
    /// audio is on disk and nothing can read it. The 2026-09-21 14:02 recording is an hour and
    /// twelve minutes in exactly that state, and the phase it left the app in reads "Writing the
    /// audio file" while nothing writes anything. Closing the segment is always the better answer:
    /// it costs the last seconds of the call, and the alternative is all of it.
    static let stopTimeoutSeconds: Double = 15

    /// Stops a stream, or gives up waiting for the answer.
    ///
    /// The stop and an independent deadline resolve one continuation. When the deadline wins the
    /// stream is left to the system, and the segment is finished anyway, which writes the index of
    /// everything already recorded. An error the stop reports still comes back, except the
    /// "already stopped" answer a second stop returns.
    private static func stop(_ stream: SCStream, within seconds: Double) async throws {
        nonisolated(unsafe) let stream = stream
        try await stop(
            { completion in stream.stopCapture(completionHandler: completion) },
            within: seconds
        )
    }

    /// Stops a stream without joining its completion handler. The handler and the deadline both
    /// resolve one continuation; a stop that never answers is left to the system.
    nonisolated static func stop(
        _ stopCapture: @escaping @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void,
        within seconds: Double,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async throws {
        let race = CaptureStopRace()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                race.install(continuation)
                let deadline = Task {
                    await sleep(.seconds(seconds))
                    race.resolve(.timedOut)
                }
                race.attach(deadline)
                stopCapture { error in race.resolve(.completed(error)) }
            }
        } onCancel: {
            race.resolve(.cancelled)
        }
        switch outcome {
        case let .completed(error):
            if let error, !Self.isAlreadyStoppedError(error) { throw error }
        case .timedOut, .cancelled:
            Logger(subsystem: "local.callrecorder.app", category: "capture")
                .notice(
                    "the capture stream did not confirm its stop within \(Int(seconds), privacy: .public) s; the segment was closed anyway"
                )
        }
    }

    /// Cleanup for a start that never became a capture: stop what started, then make the router
    /// terminal whether the stop answers or not. The start's own error is the one reported.
    nonisolated static func stopFailedStart(
        _ stopCapture: @escaping @Sendable (@escaping @Sendable ((any Error)?) -> Void) -> Void,
        cancel: @escaping @Sendable () -> Void,
        within seconds: Double,
        sleep: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async {
        do {
            try await stop(stopCapture, within: seconds, sleep: sleep)
        } catch {
            // The readiness or start error is already the answer; this path only cleans up.
        }
        cancel()
    }
}

private enum CaptureStopOutcome: @unchecked Sendable {
    case completed((any Error)?)
    case timedOut
    case cancelled
}

private final class CaptureStopRace: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<CaptureStopOutcome, Never>?
    private var pending: CaptureStopOutcome?
    private var resolved = false
    private var deadline: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<CaptureStopOutcome, Never>) {
        lock.lock()
        if let pending {
            lock.unlock()
            continuation.resume(returning: pending)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func attach(_ deadline: Task<Void, Never>) {
        lock.lock()
        let isResolved = resolved
        if !isResolved { self.deadline = deadline }
        lock.unlock()
        if isResolved { deadline.cancel() }
    }

    func resolve(_ outcome: CaptureStopOutcome) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        let continuation = self.continuation
        self.continuation = nil
        let deadline = self.deadline
        self.deadline = nil
        if continuation == nil { pending = outcome }
        lock.unlock()
        continuation?.resume(returning: outcome)
        deadline?.cancel()
    }
}

/// Measures both audio tracks without saving either one.
private final class MicrophoneMeteringRouter: NSObject, SCStreamOutput, @unchecked Sendable {
    let queue = DispatchQueue(label: "local.callrecorder.capture.monitor.microphone")
    let systemQueue = DispatchQueue(label: "local.callrecorder.capture.monitor.system")
    private let microphone: AudioLevelMeter
    private let system: AudioLevelMeter

    init(microphone: AudioLevelMeter, system: AudioLevelMeter) {
        self.microphone = microphone
        self.system = system
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        switch outputType {
        case .microphone:
            microphone.observe(sampleBuffer)
        case .audio:
            system.observe(sampleBuffer)
        case .screen:
            return
        @unknown default:
            return
        }
    }
}
