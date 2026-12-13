import Foundation

/// Speech from the web app turned into text on this Mac, with whisper.cpp:
/// the sound never leaves the Mac. Offered only when `whisper-cli` and a
/// model are on it (`brew install whisper-cpp`, and a ggml model in
/// ~/.cache/whisper or ClaudeHub's own folder in Application Support).
enum Dictation {
    struct Failure: Error { let message: String }

    private static let tools = ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
    /// Best first. The turbo model is as good for dictation as the full one
    /// and several times faster.
    private static let models = ["ggml-large-v3-turbo.bin", "ggml-large-v3-turbo-q8_0.bin",
                                 "ggml-large-v3-turbo-q5_0.bin", "ggml-large-v3.bin",
                                 "ggml-medium.bin", "ggml-small.bin"]

    private static var folders: [URL] {
        let fm = FileManager.default
        return [fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/whisper"),
                fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("ClaudeHub/whisper")]
    }

    static var tool: String? { tools.first { FileManager.default.isExecutableFile(atPath: $0) } }

    static var model: URL? {
        for name in models {
            for folder in folders {
                let file = folder.appendingPathComponent(name)
                if FileManager.default.fileExists(atPath: file.path) { return file }
            }
        }
        return nil
    }

    /// Silero, if it is there: whisper then skips the silences, which is
    /// where it otherwise makes up a line ("Ondertiteling door …").
    private static var vadModel: URL? {
        for folder in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            if let name = names.sorted().last(where: { $0.hasPrefix("ggml-silero") && $0.hasSuffix(".bin") }) {
                return folder.appendingPathComponent(name)
            }
        }
        return nil
    }

    static var isAvailable: Bool { tool != nil && model != nil }

    /// One at a time: the model takes the GPU.
    private static let queue = DispatchQueue(label: "be.optimize.claudehub.dictation")

    /// `wav` is 16 kHz mono 16-bit, as the page sends it. `language` is a
    /// code like "nl", or nil to let whisper tell. `prompt` is what came
    /// before: the conversation and the message so far, so that names and
    /// terms from it come out spelled the same way.
    static func transcribe(_ wav: Data, language: String?, prompt: String,
                           done: @escaping (Result<String, Failure>) -> Void) {
        guard let tool, let model else {
            return done(.failure(Failure(message: "Dictation needs whisper.cpp and a model on the Mac.")))
        }
        let vad = vadModel
        queue.async {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("claudehub-dictation-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: file) }
            guard (try? wav.write(to: file)) != nil else {
                return done(.failure(Failure(message: "Could not keep the recording for a moment.")))
            }
            let code = language.flatMap { $0.range(of: "^[a-z]{2,3}$", options: .regularExpression) != nil ? $0 : nil }
            var arguments = ["-m", model.path, "-f", file.path, "-l", code ?? "auto", "-nt", "-np", "-sns"]
            if let vad { arguments += ["--vad", "-vm", vad.path] }
            let hint = String(prompt.replacingOccurrences(of: "\n", with: " ").suffix(600))
            if !hint.isEmpty { arguments += ["--prompt", hint] }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            do { try process.run() } catch {
                return done(.failure(Failure(message: "Could not start whisper on the Mac.")))
            }
            let deadline = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: deadline)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            deadline.cancel()
            guard process.terminationStatus == 0 else {
                return done(.failure(Failure(message: "Whisper stopped without an answer.")))
            }
            done(.success(clean(String(decoding: data, as: UTF8.self))))
        }
    }

    /// Whisper's pieces as one text, without what it is known to make up
    /// over silence or noise.
    static func clean(_ output: String) -> String {
        let madeUp = try? NSRegularExpression(pattern: #"""
            (?ix) amara\.org | ^ondertitel | tv\ gelderland | ^\[.*\]$ | ^\(.*\)$ | ^\*.*\*$
            | ^(bedankt\ voor\ het\ kijken|thanks\ for\ watching|thank\ you\ for\ watching)[.!]?$
            """#)
        return output
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                !line.isEmpty
                    && madeUp?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) == nil
            }
            .joined(separator: " ")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
