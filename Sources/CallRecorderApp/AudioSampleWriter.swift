import AVFoundation
import CoreMedia
import Foundation
import OSLog

enum AudioSampleWriterError: LocalizedError {
    case invalidAudioFormat
    case outputExists(URL)
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAudioFormat:
            "The captured audio format is invalid."
        case let .outputExists(url):
            "The audio output already exists: \(url.lastPathComponent)"
        case let .writerFailed(message):
            "The audio writer failed: \(message)"
        }
    }
}

final class AudioSampleWriter: @unchecked Sendable {
    private struct FinishContext {
        let writer: AVAssetWriter
        let firstPresentationTime: CMTime
        let lastPresentationEnd: CMTime
    }

    private let destination: URL
    private let partial: URL
    private let lock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstPresentationTime: CMTime?
    private var lastPresentationEnd: CMTime?
    private var appendError: (any Error)?
    private var droppedSamples = 0
    private var saidUnreadableFormat = false
    private let logger = Logger(subsystem: "local.callrecorder.app", category: "capture")

    /// How long a sample may wait for the encoder before it is dropped.
    ///
    /// A capture stream delivers samples in real time, so the wait has to be bounded: the stream
    /// stays in step by losing a sample, never by holding the queue. The budget is well under the
    /// twenty milliseconds one buffer covers, so the next sample still finds the encoder free.
    private static let readinessPatienceMilliseconds = 16

    /// How long one wait step sleeps for.
    private static let readinessStepMilliseconds: UInt32 = 2

    /// Whether this track has stopped writing, and the sentence the encoder gave for it.
    ///
    /// A track that failed after it started is the one loss a meter cannot see: the capture keeps
    /// delivering buffers, so a level taken on arrival goes on moving while nothing reaches the
    /// file. The popover reads this to say so instead of drawing a working bar over a dead track.
    var failure: String? {
        lock.lock()
        defer { lock.unlock() }
        return appendError?.localizedDescription
    }

    init(destination: URL) {
        self.destination = destination
        let partialName = ".\(destination.deletingPathExtension().lastPathComponent)"
            + "-\(UUID().uuidString).partial.\(destination.pathExtension)"
        partial = destination.deletingLastPathComponent().appending(path: partialName)
    }

    /// Appends one captured buffer. Returns false when bounded back-pressure handling deliberately
    /// drops the sample; callers that prove source readiness must not count that as writable audio.
    @discardableResult
    func append(_ sampleBuffer: CMSampleBuffer) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let appendError { throw appendError }
        // A description with no rate or no channel in it is not a track that failed: it is one
        // buffer the capture handed over while the input device was settling, and it is skipped the
        // way a sample the encoder was late for is skipped below. This writer is asked for its
        // format by the first buffer it ever sees, so without this the first microphone buffer of a
        // browser call opens no track and the router cancels that whole side: measured on
        // 2026-09-23, two calls that had started by themselves carried no channel in that buffer.
        guard Self.describesATrack(sampleBuffer) else {
            droppedSamples += 1
            noteUnreadableFormat()
            return false
        }
        do {
            let input = try prepareWriter(for: sampleBuffer)
            guard waitForReadiness(input) else {
                // The encoder is behind. This used to throw, and the router reads any throw as a
                // failed track and cancels that whole source: a disk still busy with the last
                // call's audio cost the next call one entire side of it. A dropped sample is a
                // click; losing the track is a call without the other person in it.
                if let appendError { throw appendError }
                droppedSamples += 1
                return false
            }
            guard input.append(sampleBuffer) else {
                throw AudioSampleWriterError.writerFailed(
                    writer?.error?.localizedDescription ?? "sample append failed"
                )
            }
            let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            let end = duration.isValid && duration.isNumeric
                ? presentation + duration
                : presentation
            if let previousEnd = lastPresentationEnd {
                if end > previousEnd { lastPresentationEnd = end }
            } else {
                lastPresentationEnd = end
            }
            return true
        } catch {
            appendError = error
            throw error
        }
    }

    func finish() async throws -> CapturedAudioSource? {
        guard let context = try prepareFinish() else {
            if FileManager.default.fileExists(atPath: partial.path) {
                try FileManager.default.removeItem(at: partial)
            }
            return nil
        }

        await context.writer.finishWriting()
        guard context.writer.status == .completed else {
            throw AudioSampleWriterError.writerFailed(
                context.writer.error?.localizedDescription ?? "finish failed"
            )
        }
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw AudioSampleWriterError.outputExists(destination)
        }
        try FileManager.default.moveItem(at: partial, to: destination)
        if droppedSamples > 0 {
            logger.notice(
                "capture dropped \(self.droppedSamples, privacy: .public) samples under back pressure"
            )
        }
        return CapturedAudioSource(
            fileURL: destination,
            firstPresentationSeconds: CMTimeGetSeconds(context.firstPresentationTime),
            durationSeconds: max(
                0,
                CMTimeGetSeconds(context.lastPresentationEnd - context.firstPresentationTime)
            ),
            droppedSamples: droppedSamples > 0 ? droppedSamples : nil
        )
    }

    /// Waits a bounded moment for the encoder to accept another sample.
    ///
    /// The lock is released while waiting, so a stop that arrives during a stall is not held behind
    /// the wait. Returns false when the patience ran out, which is the caller's cue to drop.
    private func waitForReadiness(_ input: AVAssetWriterInput) -> Bool {
        var waited = 0
        while !input.isReadyForMoreMediaData {
            // A failure recorded while waiting is the real answer, and the caller reports it.
            if appendError != nil { return true }
            guard waited < Self.readinessPatienceMilliseconds else { return false }
            lock.unlock()
            usleep(Self.readinessStepMilliseconds * 1_000)
            lock.lock()
            waited += Int(Self.readinessStepMilliseconds)
        }
        return true
    }

    func cancel() {
        lock.lock()
        writer?.cancelWriting()
        lock.unlock()
        if FileManager.default.fileExists(atPath: partial.path) {
            try? FileManager.default.removeItem(at: partial)
        }
    }

    private func prepareFinish() throws -> FinishContext? {
        lock.lock()
        defer { lock.unlock() }
        if let appendError { throw appendError }
        guard let writer, let input, let firstPresentationTime else { return nil }
        input.markAsFinished()
        return FinishContext(
            writer: writer,
            firstPresentationTime: firstPresentationTime,
            lastPresentationEnd: lastPresentationEnd ?? firstPresentationTime
        )
    }

    private func prepareWriter(for sampleBuffer: CMSampleBuffer) throws -> AVAssetWriterInput {
        if let input { return input }
        guard
            let format = CMSampleBufferGetFormatDescription(sampleBuffer),
            CMFormatDescriptionGetMediaType(format) == kCMMediaType_Audio,
            let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else { throw AudioSampleWriterError.invalidAudioFormat }
        let stream = description.pointee
        guard stream.mSampleRate > 0, stream.mChannelsPerFrame > 0 else {
            throw AudioSampleWriterError.invalidAudioFormat
        }
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw AudioSampleWriterError.outputExists(destination)
        }
        // The rate follows the format the capture delivered. The system track keeps the 128 kbps it
        // has always been written at, because that is where this number came from; a Bluetooth
        // headset's microphone is 24 kHz mono, and AAC refuses 128 kbps for it when the source
        // format hint says what the source is. Measured on 2026-10-09: startWriting answered
        // "Cannot Encode Media" (-11861, underlying -12651) on the first buffer of every recording
        // made on AirPods, and the microphone track was then dropped with nothing said.
        let preferred = Self.bitRate(for: stream)
        do {
            return try startWriter(for: sampleBuffer, format: format, bitRate: preferred)
        } catch {
            // A track is worth more than the settings it was first asked for: an encoder that
            // refuses the rate is asked again without one, and one that refuses the hint is given
            // its samples alone. The format goes as it came from the capture either way.
            logger.notice(
                "capture could not start a track at \(preferred, privacy: .public) bps; writing it without a rate"
            )
            return try startWriter(for: sampleBuffer, format: format, bitRate: nil, usesHint: false)
        }
    }

    /// Opens a track with the given settings, or throws what the writer said.
    private func startWriter(
        for sampleBuffer: CMSampleBuffer,
        format: CMFormatDescription,
        bitRate: Int?,
        usesHint: Bool = true
    ) throws -> AVAssetWriterInput {
        guard let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else { throw AudioSampleWriterError.invalidAudioFormat }
        let stream = description.pointee
        let writer = try AVAssetWriter(outputURL: partial, fileType: .m4a)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: stream.mSampleRate,
            AVNumberOfChannelsKey: Int(stream.mChannelsPerFrame),
        ]
        if let bitRate { settings[AVEncoderBitRateKey] = bitRate }
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: settings,
            sourceFormatHint: usesHint ? format : nil
        )
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else {
            writer.cancelWriting()
            throw AudioSampleWriterError.invalidAudioFormat
        }
        writer.add(input)
        guard writer.startWriting() else {
            writer.cancelWriting()
            if FileManager.default.fileExists(atPath: partial.path) {
                try? FileManager.default.removeItem(at: partial)
            }
            throw AudioSampleWriterError.writerFailed(
                writer.error?.localizedDescription ?? "start failed"
            )
        }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        writer.startSession(atSourceTime: presentation)
        self.writer = writer
        self.input = input
        firstPresentationTime = presentation
        lastPresentationEnd = presentation
        return input
    }

    /// The rate a track is encoded at, for the format the capture delivered.
    ///
    /// 128 kbps is what the call's other side has always been written at, and it is right for the
    /// 48 kHz stereo it arrives in. Two bits per sample per channel is at or under what the encoder
    /// accepts at every other format the capture delivers, and the cap leaves the system track at
    /// the rate it has always had.
    static func bitRate(for stream: AudioStreamBasicDescription) -> Int {
        min(128_000, Int(stream.mSampleRate * Double(stream.mChannelsPerFrame)) * 2)
    }

    /// Whether a captured buffer carries a format a track can be opened with.
    ///
    /// The same two numbers the track's own format hint needs, asked before anything is created: a
    /// sample rate and at least one channel. A description missing either is one the capture
    /// handed over while the input device was settling, and it describes no audio to write.
    private static func describesATrack(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard
            let format = CMSampleBufferGetFormatDescription(sampleBuffer),
            CMFormatDescriptionGetMediaType(format) == kCMMediaType_Audio,
            let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)
        else { return false }
        return description.pointee.mSampleRate > 0 && description.pointee.mChannelsPerFrame > 0
    }

    /// Says once what a buffer this writer could not open a track from was made of.
    ///
    /// Called with the lock held, and only the first time: the buffers come in real time, and the
    /// first line already carries the numbers that say which device was settling.
    private func noteUnreadableFormat() {
        guard !saidUnreadableFormat else { return }
        saidUnreadableFormat = true
        logger.notice("capture skipped a buffer with no usable format; the track waits for one")
    }
}
