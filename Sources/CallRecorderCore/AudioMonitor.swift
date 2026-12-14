import Foundation

/// What a live audio monitor can say about the two tracks of a capture.
///
/// The popover draws the microphone and the system audio side by side, before a call and during
/// one. The system track has one failure the microphone cannot show: ScreenCaptureKit delivers a
/// stream of exact zeroes when its tap is bound to a Bluetooth route that is already in call mode,
/// and the app then records digital silence as if it were a quiet room.
///
/// A room always has a floor of noise, so a microphone in a silent room delivers something. Zeroes
/// are not a quiet room: they are the signature of a tap that is not receiving audio at all. That
/// is the distinction this type draws, and the reason a bar alone is not enough.
public enum AudioMonitor {
    /// How long a capture may run before exact silence on a track is called a fault.
    ///
    /// Long enough for the first buffers to arrive, short enough to act on during a call. The
    /// number is read by the popover, which says so while the call is still running.
    public static let deadTrackSeconds: Double = 8

    /// What one track is doing, in the words a person needs.
    public enum Track: Equatable, Sendable {
        /// Nothing is capturing: no recording and no check.
        case notListening
        /// Listening, and nothing has arrived yet.
        case waiting
        /// Sound is arriving, but below the threshold that counts as speech.
        case quiet
        /// Sound is arriving and it is loud enough to be speech.
        case audible
        /// Not one non-zero sample has arrived since the capture started.
        case dead

        public var isWarning: Bool { self == .dead }
    }

    /// One reading per track, and how long the capture has been listening.
    public struct Reading: Equatable, Sendable {
        public let listening: Bool
        public let seconds: Double
        public let microphoneDecibels: Double?
        public let microphoneHasSignal: Bool
        public let systemDecibels: Double?
        public let systemHasSignal: Bool

        public init(
            listening: Bool,
            seconds: Double,
            microphoneDecibels: Double?,
            microphoneHasSignal: Bool,
            systemDecibels: Double?,
            systemHasSignal: Bool
        ) {
            self.listening = listening
            self.seconds = seconds
            self.microphoneDecibels = microphoneDecibels
            self.microphoneHasSignal = microphoneHasSignal
            self.systemDecibels = systemDecibels
            self.systemHasSignal = systemHasSignal
        }

        /// A capture nobody is making, which is the idle popover.
        public static let idle = Reading(
            listening: false,
            seconds: 0,
            microphoneDecibels: nil,
            microphoneHasSignal: false,
            systemDecibels: nil,
            systemHasSignal: false
        )

        public var microphone: Track {
            state(
                listening: listening,
                seconds: seconds,
                hasHeardAnything: microphoneHasSignal,
                decibels: microphoneDecibels
            )
        }

        public var system: Track {
            state(
                listening: listening,
                seconds: seconds,
                hasHeardAnything: systemHasSignal,
                decibels: systemDecibels
            )
        }

        /// Whether the system track has failed in the way this monitor exists to catch.
        public var systemAudioIsMissing: Bool {
            listening && !systemHasSignal && seconds >= deadTrackSeconds
        }
    }

    /// The state one track is in.
    ///
    /// The grace period applies only until something has been heard: a track that has delivered a
    /// single non-zero sample is working, and its silence afterwards is a quiet room rather than a
    /// dead tap.
    public static func state(
        listening: Bool,
        seconds: Double,
        hasHeardAnything: Bool,
        decibels: Double?
    ) -> Track {
        guard listening else { return .notListening }
        guard hasHeardAnything else {
            return seconds >= deadTrackSeconds ? .dead : .waiting
        }
        guard let decibels, decibels >= AudioLevels.speechThresholdDecibels else { return .quiet }
        return .audible
    }

    /// The sentence under the system row, and whether it is a warning.
    ///
    /// The warning names the one action that has been measured to work: an output that is not the
    /// Bluetooth headset the capture is bound to.
    public static func systemAdvice(_ track: Track) -> (text: String, warning: Bool) {
        switch track {
        case .notListening:
            return ("Not listening. A check shows both levels before a call.", false)
        case .waiting:
            return ("Listening…", false)
        case .quiet:
            return ("Quiet. Nothing is playing on this Mac right now.", false)
        case .audible:
            return ("Hearing the call's audio.", false)
        case .dead:
            return (
                "No system audio. Switch the output to wired headphones or the monitor, then "
                    + "check again.",
                true
            )
        }
    }

    /// The sentence under the microphone row.
    public static func microphoneAdvice(_ track: Track) -> (text: String, warning: Bool) {
        switch track {
        case .notListening:
            return ("Not listening.", false)
        case .waiting:
            return ("Listening…", false)
        case .quiet:
            return ("Quiet. Say something and watch the bar.", false)
        case .audible:
            return ("Hearing you.", false)
        case .dead:
            return ("No signal from the microphone.", true)
        }
    }
}
