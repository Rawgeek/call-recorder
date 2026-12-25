import CallRecorderCore
import AVFoundation
import Foundation
@testable import CallRecorderApp

/// External tools some suites drive.
///
/// A few tests exercise the real capture and transcription path, which runs ffmpeg, ffprobe,
/// and a Python speaker script. A machine without those tools cannot run them, and without a
/// gate a missing tool would read as a failing feature. Each condition is evaluated once.
enum TestEnvironment {
    /// ffmpeg and ffprobe, the pair capture finalization runs.
    static let hasFFmpeg: Bool = {
        let locator = ToolLocator.standard
        return locator.locate("ffmpeg") != nil && locator.locate("ffprobe") != nil
    }()

    /// The package this suite was built from, which the scripts it drives live in.
    static let packageRoot = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    /// Whether the machine is a desktop rather than a CI image.
    ///
    /// The speaker suite runs a real Python interpreter and waits on its standard output. On a
    /// CI image the interpreter is present but its pipes behave differently, so the suite is
    /// skipped there. The same behaviour is covered on any Mac, and by the app itself.
    static let canRunSpeakerScript = ProcessInfo.processInfo.environment["CI"] == nil

    /// Whether stopping a running command can be measured by wall-clock time here.
    ///
    /// The stop tests assert that a cancelled command ends within seconds. Delivering the
    /// signal needs threads to be free: on a small CI virtual machine the interpreter's pool is
    /// starved, and the assertion then measures the machine instead of the stop. The stop path
    /// itself is covered by the app on any desktop.
    static let canMeasureProcessStop = ProcessInfo.processInfo.environment["CI"] == nil
    /// Whether an audio input is connected, which a capture of the microphone needs.
    static let hasMicrophoneInput: Bool = {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        return !discovery.devices.isEmpty
    }()
    /// Whether this machine can run a real microphone capture: a desktop, with an input.
    ///
    /// The capture also needs Screen Recording, which is granted per copy of the app: a machine
    /// that has not granted it to the test runner skips the measurement rather than failing, and
    /// the app itself covers the same path where it runs.
    static let canCaptureMicrophone = canRunSpeakerScript && hasMicrophoneInput
    /// The app's own Application Support folder, where models are installed.
    static let applicationDirectory: URL = {
        if let override = ProcessInfo.processInfo.environment[
            "CALL_RECORDER_TEST_APPLICATION_DIRECTORY"
        ], !override.isEmpty {
            return URL(filePath: override, directoryHint: .isDirectory)
        }
        return FileManager.default
            .homeDirectoryForCurrentUser
            .appending(
                path: "Library/Application Support/CallRecorder",
                directoryHint: .isDirectory
            )
    }()
    /// The Python environment the app runs the transcription model in.
    static let speechRuntimePython: URL? = {
        guard let python = SpeechRuntimeRequirement.python(applicationDirectory: applicationDirectory),
            FileManager.default.isExecutableFile(atPath: python.path)
        else { return nil }
        let probe = SpeechRuntimeRequirement.modules.map { "import \($0)" }.joined(separator: "; ")
        guard
            let outcome = try? ProcessRunner.run(executable: python, arguments: ["-c", probe]),
            outcome.exitCode == 0
        else { return nil }
        return python
    }()
    /// The transcription model as the app installs it: the revision folder holding a config.
    static let transcriptionModel: URL? = {
        guard let model = SupportingModel.catalog.first(where: { $0.id == SupportingModel.speechModelID })
        else { return nil }
        let root = model.repositoryDirectory(in: applicationDirectory)
        let revisions = (try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil
        )) ?? []
        return revisions.first {
            FileManager.default.fileExists(atPath: $0.appending(path: "config.json").path)
                && FileManager.default.fileExists(atPath: $0.appending(path: "weights.safetensors").path)
                && FileManager.default.fileExists(atPath: $0.appending(path: "tokenizer.model").path)
        }
    }()
    /// The speech synthesiser macOS ships. The engine suite uses it to make audio worth reading,
    /// so the test does not depend on somebody's recording being in the checkout.
    static let speechSynthesiser = URL(filePath: "/usr/bin/say")
    /// Whether the transcription model can be run on this Mac at all: an interpreter holding the
    /// two modules, the model's files, ffmpeg, and the synthesiser.
    static let canRunTranscriptionModel = hasFFmpeg
        && speechRuntimePython != nil
        && transcriptionModel != nil
        && FileManager.default.isExecutableFile(atPath: speechSynthesiser.path)

    /// A recording a run of the suite was told to read, when one was named.
    ///
    /// The engine suite makes its own speech, so it runs anywhere. Reading a call of the user's own
    /// is the check that measures a real meeting, and it is asked for by name:
    ///
    ///   CALL_RECORDER_TRANSCRIBE_AUDIO=/path/to/track.m4a swift test --filter RealCallTests
    ///
    /// A file that is not there is a failure rather than a skip, so a mistyped path is answered
    /// instead of passing quietly.
    static let namedRecording: URL? = ProcessInfo.processInfo
        .environment["CALL_RECORDER_TRANSCRIBE_AUDIO"]
        .map { URL(filePath: $0) }

    /// Whether this run was told to read a recording of its own.
    static let canReadNamedRecording = canRunTranscriptionModel && namedRecording != nil

    /// Whether the speaker script can run here: an interpreter that holds what `diarize.py` reads.
    ///
    /// The transcription modules are not the speaker ones. 0.1.33 reads a call with a package that
    /// the speaker separation does not use, and the environment both run in has to hold both.
    static let speakerRuntimePython: URL? = {
        guard let python = speechRuntimePython else { return nil }
        let probe = "import pyannote.audio, torch"
        guard
            let outcome = try? ProcessRunner.run(executable: python, arguments: ["-c", probe]),
            outcome.exitCode == 0
        else { return nil }
        return python
    }()

    /// The speaker script as the app wires it, from the checkout this suite was built from.
    static let diarizationScript: URL? = {
        let url = packageRoot.appending(path: "Sources/CallRecorderApp/diarize.py")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }()

    /// Test-only interpreter and packages, named by CI so the crop regressions run on a fresh Mac.
    ///
    /// A supplied value is used even when it is wrong: a broken configuration has to fail the
    /// tests it names, not quietly gate them off.
    static let diarizationCropConfiguration = (
        python: ProcessInfo.processInfo.environment["CALL_RECORDER_TEST_DIARIZATION_PYTHON"]
            .map { URL(filePath: $0) },
        sitePackages: ProcessInfo.processInfo.environment[
            "CALL_RECORDER_TEST_DIARIZATION_SITE_PACKAGES"
        ].map { URL(filePath: $0) }
    )

    /// The speaker packages the app installed, wherever the runtime that reads them lives.
    ///
    /// The reader is loaded from this source by path, so a suite can check the crop boundary on a
    /// machine whose managed interpreter is missing, as long as a local one holds numpy and torch.
    static let speakerSitePackages: URL? = {
        if let supplied = diarizationCropConfiguration.sitePackages {
            return supplied
        }
        let lib = applicationDirectory.appending(path: "python/lib", directoryHint: .isDirectory)
        let versions =
            (try? FileManager.default.contentsOfDirectory(at: lib, includingPropertiesForKeys: nil))
            ?? []
        for version in versions {
            let packages = version.appending(path: "site-packages", directoryHint: .isDirectory)
            let reader = packages.appending(path: "pyannote/audio/core/io.py")
            if FileManager.default.fileExists(atPath: reader.path) {
                return packages
            }
        }
        return nil
    }()

    /// An interpreter that can run the script's arithmetic and torch, with the reader available.
    static let diarizationCropPython: URL? = {
        if let supplied = diarizationCropConfiguration.python {
            return supplied
        }
        guard speakerSitePackages != nil else { return nil }
        let candidates = [
            speakerRuntimePython,
            URL(filePath: "/usr/local/bin/python3"),
            URL(filePath: "/opt/homebrew/bin/python3"),
        ].compactMap { $0 }
        for candidate in candidates {
            guard FileManager.default.isExecutableFile(atPath: candidate.path) else { continue }
            guard
                let outcome = try? ProcessRunner.run(
                    executable: candidate,
                    arguments: ["-c", "import numpy, torch"]
                ),
                outcome.exitCode == 0
            else { continue }
            return candidate
        }
        return nil
    }()

    static let isDiarizationCropConfigured =
        diarizationCropConfiguration.python != nil
        || diarizationCropConfiguration.sitePackages != nil

    static let canRunDiarizationCrop =
        isDiarizationCropConfigured
        || (diarizationCropPython != nil && speakerSitePackages != nil)

    /// A recording a run was told to take a whole call from, when one was named.
    ///
    /// The engine suite reads a recording and measures it. This one drives the same recording
    /// through every stage a finished call takes, so it is asked for by name as well:
    ///
    ///   CALL_RECORDER_PIPELINE_AUDIO=/path/to/system.m4a swift test --filter RealPipelineTests
    static let pipelineRecording: URL? = ProcessInfo.processInfo
        .environment["CALL_RECORDER_PIPELINE_AUDIO"]
        .map { URL(filePath: $0) }

    /// Whether this run was told to take a whole call from a recording of its own.
    static let canRunWholePipeline = canRunTranscriptionModel
        && pipelineRecording != nil
        && speakerRuntimePython != nil
        && diarizationScript != nil
        && ToolLocator.standard.locate("ffprobe") != nil

    /// A recording a run was told to read through a remote endpoint, when one was named.
    ///
    /// The live check is asked for by name, because it sends audio to a server:
    ///
    ///   CALL_RECORDER_REMOTE_AUDIO=/path/to/call.m4a \
    ///   CALL_RECORDER_REMOTE_URL=http://host:8099 \
    ///   swift test --filter LiveRemoteSpeechTests
    ///
    /// A token, when the endpoint needs one, is read from CALL_RECORDER_REMOTE_TOKEN and never
    /// printed.
    static let remoteSpeechRecording: URL? = ProcessInfo.processInfo
        .environment["CALL_RECORDER_REMOTE_AUDIO"]
        .map { URL(filePath: $0) }

    static let remoteSpeechURL = ProcessInfo.processInfo.environment["CALL_RECORDER_REMOTE_URL"]
    static let remoteSpeechToken = ProcessInfo.processInfo.environment["CALL_RECORDER_REMOTE_TOKEN"]
    static let remoteSpeechModel = ProcessInfo.processInfo.environment["CALL_RECORDER_REMOTE_MODEL"] ?? ""

    /// Whether this run was told to read a recording through a real endpoint.
    static let canRunRemoteSpeech = hasFFmpeg
        && remoteSpeechRecording != nil
        && remoteSpeechURL?.isEmpty == false
}
