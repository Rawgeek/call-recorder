import CoreMedia
import Foundation
import OSLog
import ScreenCaptureKit

final class MicrophoneSampleGate: @unchecked Sendable {
    private let lock = NSLock()
    private var receivedSample = false
    private var waiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    func signal() {
        lock.lock()
        receivedSample = true
        let continuations = Array(waiters.values)
        waiters.removeAll()
        lock.unlock()
        continuations.forEach { $0.resume(returning: true) }
    }

    func wait(timeout: Duration) async -> Bool {
        let token = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.lock()
                if receivedSample {
                    lock.unlock()
                    continuation.resume(returning: true)
                    return
                }
                waiters[token] = continuation
                let alreadyCancelled = Task.isCancelled
                lock.unlock()
                if alreadyCancelled {
                    resolve(token: token, value: false)
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.resolve(token: token, value: false)
                }
            }
        } onCancel: {
            resolve(token: token, value: false)
        }
    }

    private func resolve(token: UUID, value: Bool) {
        lock.lock()
        let continuation = waiters.removeValue(forKey: token)
        lock.unlock()
        continuation?.resume(returning: value)
    }
}

final class AudioCaptureRouter: NSObject, SCStreamOutput, @unchecked Sendable {
    private let logger = Logger(subsystem: "local.callrecorder.app", category: "capture")

    private enum WriterOutcome: Sendable {
        case success(CapturedAudioSource?)
        case failure(String)
    }

    let systemQueue = DispatchQueue(label: "local.callrecorder.capture.system")
    let microphoneQueue = DispatchQueue(label: "local.callrecorder.capture.microphone")
    private let systemWriter: AudioSampleWriter
    private let microphoneWriter: AudioSampleWriter
    private let microphoneSampleGate = MicrophoneSampleGate()
    private let cancelLock = NSLock()
    private var cancelled = false
    /// The level of everything the capture delivers, which is what the silence rail reads.
    private let levels: AudioLevelMeter
    /// The microphone track on its own, which is what the Settings level row draws.
    ///
    /// A second meter rather than the one above, because the two questions are different: the rail
    /// asks whether the call went quiet, and the row asks whether the microphone is hearing the
    /// person in front of it. One meter cannot answer both: the other side of a call is loud enough
    /// to hold a shared meter up while the room is silent.
    private let microphoneLevels: AudioLevelMeter
    /// The system track on its own, for the popover's audio monitor.
    ///
    /// The shared meter is the rail's answer to "has the call gone quiet", and a microphone in the
    /// room holds it up while the system tap delivers nothing. This one is fed by the system output
    /// alone, so the monitor can say which track is missing.
    private let systemLevels: AudioLevelMeter

    init(
        paths: CaptureSourcePaths,
        levels: AudioLevelMeter,
        microphoneLevels: AudioLevelMeter,
        systemLevels: AudioLevelMeter = AudioLevelMeter()
    ) {
        systemWriter = AudioSampleWriter(destination: paths.system)
        microphoneWriter = AudioSampleWriter(destination: paths.microphone)
        self.levels = levels
        self.microphoneLevels = microphoneLevels
        self.systemLevels = systemLevels
    }

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        receive(sampleBuffer, of: outputType)
    }

    /// Whether the system track has stopped writing, and what the encoder said about it.
    ///
    /// Read by the popover's monitor. A track that failed keeps receiving buffers, so the level of
    /// a working bar is not evidence the file is growing; this is.
    var systemTrackFailure: String? { systemWriter.failure }

    /// The same answer for the microphone track.
    var microphoneTrackFailure: String? { microphoneWriter.failure }

    func receive(_ sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        cancelLock.lock()
        guard !cancelled else {
            cancelLock.unlock()
            return
        }
        defer { cancelLock.unlock() }
        do {
            switch outputType {
            case .audio:
                // The meters are fed after the write, and only when it succeeded, so a moving bar
                // means the sample reached the file rather than merely that it arrived. A level
                // taken on arrival moved over a dead track on 2026-10-09, when the encoder refused
                // the AirPods format and the whole microphone side was cancelled.
                guard try systemWriter.append(sampleBuffer) else { return }
                levels.observe(sampleBuffer)
                systemLevels.observe(sampleBuffer)
            case .microphone:
                let appended = try microphoneWriter.append(sampleBuffer)
                // Readiness means more than receiving a callback: the AirPods format must also be
                // accepted by the writer before the app tells the user recording has begun.
                if appended { microphoneSampleGate.signal() }
                guard appended else { return }
                levels.observe(sampleBuffer)
                microphoneLevels.observe(sampleBuffer)
            case .screen:
                return
            @unknown default:
                return
            }
        } catch {
            // The track that just failed is named here, because a recording that holds one side is
            // the one failure a person cannot hear: the file plays, the transcript is written, and
            // only the other side is on it. The microphone track was dropped this way on every
            // recording made on AirPods until 2026-10-09, with nothing said anywhere.
            logger.error(
                "capture lost a source: \(String(describing: outputType), privacy: .public) stopped after \(error.localizedDescription, privacy: .public)"
            )
            switch outputType {
            case .audio:
                systemWriter.cancel()
            case .microphone:
                microphoneWriter.cancel()
            case .screen:
                return
            @unknown default:
                return
            }
        }
    }

    func finish(index: Int) async throws -> CaptureSegment {
        async let system = outcome(from: systemWriter)
        async let microphone = outcome(from: microphoneWriter)
        let outcomes = await (system, microphone)
        let systemSource: CapturedAudioSource?
        let microphoneSource: CapturedAudioSource?
        var failures: [String] = []
        switch outcomes.0 {
        case let .success(source): systemSource = source
        case let .failure(message):
            systemSource = nil
            failures.append("system: \(message)")
        }
        switch outcomes.1 {
        case let .success(source): microphoneSource = source
        case let .failure(message):
            microphoneSource = nil
            failures.append("microphone: \(message)")
        }
        guard systemSource != nil || microphoneSource != nil else {
            if failures.isEmpty { throw AudioCaptureError.noAudio }
            throw AudioSampleWriterError.writerFailed(failures.joined(separator: "; "))
        }
        // A segment that lost one side is kept -- the other side is the call -- and the loss is
        // written where a person can find it. This is the line whose absence let every recording
        // of 2026-10-09 hold one side while nobody could tell.
        if !failures.isEmpty {
            logger.error(
                "segment \(index, privacy: .public) was saved without one source: \(failures.joined(separator: "; "), privacy: .public)"
            )
        }
        let segment = try CaptureSegment(
            index: index,
            system: systemSource,
            microphone: microphoneSource
        )
        _ = try CaptureSegmentManifest.write(segment, in: segment.fileURL.deletingLastPathComponent())
        return segment
    }

    func waitForMicrophoneSample(timeout: Duration) async -> Bool {
        await microphoneSampleGate.wait(timeout: timeout)
    }

    func cancel() {
        cancelLock.lock()
        cancelled = true
        systemWriter.cancel()
        microphoneWriter.cancel()
        cancelLock.unlock()
    }

    private func outcome(from writer: AudioSampleWriter) async -> WriterOutcome {
        do {
            return .success(try await writer.finish())
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}
