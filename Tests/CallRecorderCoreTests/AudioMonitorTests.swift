import CallRecorderCore
import Foundation
import Testing

/// What the popover's audio monitor says about the two tracks.
///
/// A system tap delivered exact zeroes
/// for 106 minutes and nothing on any surface said so. A quiet room is a different state and has
/// to stay a different state, or the warning would fire on every silent minute of every call.
@Suite("Audio monitor")
struct AudioMonitorTests {
    private func reading(
        listening: Bool = true,
        seconds: Double = 30,
        microphone: Double? = -30,
        microphoneSignal: Bool = true,
        system: Double? = -30,
        systemSignal: Bool = true
    ) -> AudioMonitor.Reading {
        AudioMonitor.Reading(
            listening: listening,
            seconds: seconds,
            microphoneDecibels: microphone,
            microphoneHasSignal: microphoneSignal,
            systemDecibels: system,
            systemHasSignal: systemSignal
        )
    }

    @Test("nothing captured is not listening, not a fault")
    func idleIsNotListening() {
        let idle = AudioMonitor.Reading.idle
        #expect(idle.microphone == .notListening)
        #expect(idle.system == .notListening)
        #expect(!idle.systemAudioIsMissing)
    }

    @Test("a capture that has just started is waiting rather than dead")
    func theFirstSecondsAreWaiting() {
        let early = reading(seconds: 2, system: nil, systemSignal: false)
        #expect(early.system == .waiting)
        #expect(!early.systemAudioIsMissing)
        #expect(AudioMonitor.systemAdvice(early.system).warning == false)
    }

    @Test("a tap that delivers only zeroes is named as a fault once the grace period is over")
    func exactSilenceIsAFault() {
        // No non-zero sample at all, however long the call runs.
        let dead = reading(seconds: 9, system: nil, systemSignal: false)
        #expect(dead.system == .dead)
        #expect(dead.systemAudioIsMissing)
        let advice = AudioMonitor.systemAdvice(dead.system)
        #expect(advice.warning)
        // The sentence names the action, which is the one measured to work.
        #expect(advice.text.contains("wired headphones"))
    }

    @Test("a quiet room is not a dead tap")
    func roomToneIsQuietNotDead() {
        // Room tone below the speech threshold, which is what a working microphone in a silent
        // room delivers. It is quiet, and it is not a fault.
        let quiet = reading(seconds: 600, system: -66, systemSignal: true)
        #expect(quiet.system == .quiet)
        #expect(!quiet.systemAudioIsMissing)
        #expect(AudioMonitor.systemAdvice(quiet.system).warning == false)
    }

    @Test("speech on a track is the working state")
    func speechIsAudible() {
        let audible = reading(microphone: -20, system: -18)
        #expect(audible.microphone == .audible)
        #expect(audible.system == .audible)
    }

    @Test("one track can be dead while the other is working")
    func theTracksAreJudgedApart() {
        // This is the whole point of the row: a microphone in the room keeps a shared meter up
        // while the system tap delivers nothing.
        let mixed = reading(
            seconds: 300,
            microphone: -28,
            microphoneSignal: true,
            system: nil,
            systemSignal: false
        )
        #expect(mixed.microphone == .audible)
        #expect(mixed.system == .dead)
        #expect(mixed.systemAudioIsMissing)
    }

    @Test("a dead microphone is named too")
    func aDeadMicrophoneIsNamed() {
        let dead = reading(seconds: 20, microphone: nil, microphoneSignal: false)
        #expect(dead.microphone == .dead)
        #expect(AudioMonitor.microphoneAdvice(dead.microphone).warning)
    }
}
