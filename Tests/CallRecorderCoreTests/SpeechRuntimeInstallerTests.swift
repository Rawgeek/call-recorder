import Foundation
import Testing
@testable import CallRecorderApp

/// The lines a stub run reported, readable after the run has finished.
private final class ReportedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        lines.append(line)
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// The install the Models row runs, against environments with and without a pip.
///
/// An environment made by uv holds the interpreter and the packages but no pip, and every install
/// there answered "No module named pip" — a broken-looking failure of an environment that was one
/// command from working (measured on this Mac on 2026-10-08). The stub interpreters below are real
/// processes, so the sequence the installer runs is the sequence that is checked.
@Suite("Speech runtime installer")
struct SpeechRuntimeInstallerTests {
    /// A stand-in interpreter: answers the pip question, makes a pip when asked, and writes down
    /// every call it was given.
    private func stubPython(
        in directory: URL,
        pipInitially: Bool,
        ensurepipWorks: Bool = true
    ) throws -> (python: URL, log: URL) {
        let python = directory.appending(path: "python")
        let log = directory.appending(path: "calls.txt")
        let marker = directory.appending(path: "pip-exists")
        if pipInitially { try Data().write(to: marker) }
        let ensurepipLines = ensurepipWorks
            ? "touch \"\(marker.path)\"\nexit 0"
            : "echo \"ensurepip is not available\" >&2\nexit 1"
        let script = """
        #!/bin/sh
        echo "$@" >> "\(log.path)"
        if [ "$1" = "-m" ] && [ "$2" = "pip" ]; then
          if [ -f "\(marker.path)" ]; then
            echo "pip 25.0.1"
            exit 0
          fi
          echo "No module named pip" >&2
          exit 1
        fi
        if [ "$1" = "-m" ] && [ "$2" = "ensurepip" ]; then
          \(ensurepipLines)
        fi
        exit 0
        """
        try script.write(to: python, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: python.path
        )
        return (python, log)
    }

    private func scratch() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "speech-installer-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("an environment with a pip installs without being changed")
    func aWorkingPipIsLeftAlone() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (python, log) = try stubPython(in: directory, pipInitially: true)

        let outcome = SpeechRuntimeInstaller.run(python: python) { _ in }

        guard case .success = outcome else {
            Issue.record("expected the install to succeed, got \(outcome)")
            return
        }
        let calls = try String(contentsOf: log, encoding: .utf8)
        #expect(!calls.contains("ensurepip"))
        #expect(calls.contains("-m pip install mlx==0.33.0 sentencepiece==0.2.3 numpy>=1.26,<3"))
        #expect(!calls.contains("--upgrade mlx=="))
    }

    @Test("an environment made without pip is given one, then installed into")
    func aMissingPipIsBootstrapped() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (python, log) = try stubPython(in: directory, pipInitially: false)

        let outcome = SpeechRuntimeInstaller.run(python: python) { _ in }

        guard case .success = outcome else {
            Issue.record("expected the install to succeed, got \(outcome)")
            return
        }
        let calls = try String(contentsOf: log, encoding: .utf8)
        let lines = calls.split(separator: "\n").map(String.init)
        // The bootstrap comes before the install, and the install is the same one every other
        // environment gets.
        let bootstrapIndex = try #require(lines.firstIndex(of: "-m ensurepip --upgrade"))
        let installIndex = try #require(
            lines.firstIndex(of: "-m pip install mlx==0.33.0 sentencepiece==0.2.3 numpy>=1.26,<3")
        )
        #expect(bootstrapIndex < installIndex)
    }

    @Test("an environment that can make no pip reports why rather than pretending")
    func aFailedBootstrapNamesTheFault() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (python, log) = try stubPython(
            in: directory,
            pipInitially: false,
            ensurepipWorks: false
        )
        let said = ReportedLines()

        let outcome = SpeechRuntimeInstaller.run(python: python) { said.append($0) }

        guard case .failure(let message) = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }
        #expect(message.contains("ensurepip is not available"))
        // Nothing was asked of a pip that is not there.
        let calls = try String(contentsOf: log, encoding: .utf8)
        #expect(!calls.contains("pip install"))
        #expect(said.all.contains { $0.contains("no pip") })
    }

    @Test("the pip question is answered by the environment itself")
    func thePipQuestionIsReal() throws {
        let directory = try scratch()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = directory.appending(path: "other", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let (withPip, _) = try stubPython(in: directory, pipInitially: true)
        let (withoutPip, _) = try stubPython(in: other, pipInitially: false)

        #expect(SpeechRuntimeInstaller.hasPip(python: withPip))
        #expect(!SpeechRuntimeInstaller.hasPip(python: withoutPip))
    }

    @Test("rebuilding an outdated managed environment swaps atomically and removes the backup")
    func replaceManagedEnvironmentSucceedsAndCleansBackup() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let envDir = root.appending(path: "python", directoryHint: .isDirectory)
        let binDir = envDir.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let python = binDir.appending(path: "python3")
        let marker = envDir.appending(path: "marker.txt")
        try "old-3.10".write(to: marker, atomically: true, encoding: .utf8)

        let outcome = SpeechRuntimeInstaller.replaceManagedEnvironment(
            python: python,
            base: URL(filePath: "/opt/homebrew/bin/python3.15"),
            onLine: { _ in },
            create: { targetPython, _, _ in
                let targetEnv = targetPython.deletingLastPathComponent().deletingLastPathComponent()
                try? FileManager.default.createDirectory(
                    at: targetPython.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? "new-3.15".write(
                    to: targetEnv.appending(path: "marker.txt"),
                    atomically: true,
                    encoding: .utf8
                )
                return .success
            },
            installPackages: { _, _ in .success },
            verify: { _ in .ready }
        )

        guard case .success = outcome else {
            Issue.record("expected rebuild to succeed, got \(outcome)")
            return
        }
        #expect(try String(contentsOf: marker, encoding: .utf8) == "new-3.15")
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(entries == ["python"])
    }

    @Test("a failed managed rebuild restores the original environment untouched")
    func replaceManagedEnvironmentRollsBackOnFailure() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let envDir = root.appending(path: "python", directoryHint: .isDirectory)
        let binDir = envDir.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let python = binDir.appending(path: "python3")
        let marker = envDir.appending(path: "marker.txt")
        try "old-3.10".write(to: marker, atomically: true, encoding: .utf8)

        let outcome = SpeechRuntimeInstaller.replaceManagedEnvironment(
            python: python,
            base: URL(filePath: "/opt/homebrew/bin/python3.15"),
            onLine: { _ in },
            create: { targetPython, _, _ in
                let targetEnv = targetPython.deletingLastPathComponent().deletingLastPathComponent()
                try? FileManager.default.createDirectory(
                    at: targetPython.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try? "partial-new".write(
                    to: targetEnv.appending(path: "marker.txt"),
                    atomically: true,
                    encoding: .utf8
                )
                return .success
            },
            installPackages: { _, _ in .failure("pip network failure") },
            verify: { _ in .ready }
        )

        guard case .failure(let message) = outcome else {
            Issue.record("expected rebuild to fail and roll back")
            return
        }
        #expect(message.contains("pip network failure"))
        #expect(try String(contentsOf: marker, encoding: .utf8) == "old-3.10")
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(entries == ["python"])
    }

    @Test("a managed environment with a broken interpreter symlink is cleanly replaced")
    func replaceManagedEnvironmentHandlesBrokenSymlink() throws {
        let root = try scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let envDir = root.appending(path: "python", directoryHint: .isDirectory)
        let binDir = envDir.appending(path: "bin", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let python = binDir.appending(path: "python3")
        // Simulate an orphaned venv whose base Homebrew Python was uninstalled.
        try FileManager.default.createSymbolicLink(
            atPath: python.path,
            withDestinationPath: "/nonexistent/homebrew/python3.10"
        )
        #expect(!FileManager.default.isExecutableFile(atPath: python.path))

        let outcome = SpeechRuntimeInstaller.replaceManagedEnvironment(
            python: python,
            base: URL(filePath: "/opt/homebrew/bin/python3.15"),
            onLine: { _ in },
            create: { targetPython, _, _ in
                let targetBin = targetPython.deletingLastPathComponent()
                try? FileManager.default.createDirectory(
                    at: targetBin,
                    withIntermediateDirectories: true
                )
                let script = "#!/bin/sh\nexit 0\n"
                try? script.write(to: targetPython, atomically: true, encoding: .utf8)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o755],
                    ofItemAtPath: targetPython.path
                )
                return .success
            },
            installPackages: { _, _ in .success },
            verify: { targetPython in
                FileManager.default.isExecutableFile(atPath: targetPython.path)
                    ? .ready
                    : .noPython
            }
        )

        guard case .success = outcome else {
            Issue.record("expected broken-symlink rebuild to succeed, got \(outcome)")
            return
        }
        #expect(FileManager.default.isExecutableFile(atPath: python.path))
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(entries == ["python"])
    }
}
