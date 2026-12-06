// parakeet-coreml: transcribe audio files with Parakeet TDT 0.6B v3 on Core ML.
//
// Modes:
//   1) Single-shot:
//      parakeet-coreml --model <dir> --input <audio> --output-dir <dir>
//                      --output-format json [--output-filename <name>]
//   2) Warm daemon (--serve):
//      parakeet-coreml --model <dir> --serve
//      Emits {"status":"ready"} once loaded, then accepts newline-delimited JSON
//      requests on stdin:
//        {"id":"<reqId>","input":"<audio>","output_dir":"<dir>","output_filename":"transcription"}
//      Emits {"id":"<reqId>","status":"progress","progress":N} and
//      {"id":"<reqId>","status":"success","result":"<path>"} per request.
//
// The model directory is never handed to FluidAudio directly: on a failed load
// FluidAudio deletes its model folder and re-downloads it. We give it a private
// folder of symlinks and an unreachable registry, so a bad load can only remove
// those links and can never touch the user's files or reach the network.
// The symlink folder uses a deterministic cache path per canonical source model
// and is retained across runs so Core ML / ANE reuses its compiled model cache
// instead of recompiling from scratch on every invocation.

import CryptoKit
import FluidAudio
import Foundation

let toolVersion = "1.1.0 (FluidAudio 0.9.1)"
let modelFolderName = "parakeet-tdt-0.6b-v3-coreml"
let modelEntries = ["Preprocessor.mlmodelc", "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecision.mlmodelc"]
let vocabularyNames = ["parakeet_vocab.json", "parakeet_v3_vocab.json"]

let usage = """
    OVERVIEW: Parakeet TDT 0.6B v3 Core ML transcription (FluidAudio)

    USAGE: parakeet-coreml --model <model> [--serve | --input <input> --output-dir <output-dir> --output-format <output-format> [--output-filename <output-filename>]]

    OPTIONS:
      -m, --model <model>     Path to the parakeet-tdt-0.6b-v3-coreml directory
      -i, --input <input>     Path to the input audio file
      --serve                 Run as a persistent warm-model stdin/stdout JSON daemon
      --output-dir <output-dir>
                              Output directory for transcription results
      --output-format <output-format>
                              json (txt is also accepted, comma separated)
      --output-filename <output-filename>
                              Output filename without extension (default: input name)
      --version               Show the version.
      -h, --help              Show help information.
    """

struct Failure: Error { let message: String }

private let emitLock = NSLock()

func emit(_ event: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: event, options: [.sortedKeys]),
        let line = String(data: data, encoding: .utf8)
    else { return }
    emitLock.lock()
    print(line)
    fflush(stdout)
    emitLock.unlock()
}

func parseArguments(_ arguments: [String]) throws -> (values: [String: String], flags: Set<String>) {
    var values: [String: String] = [:]
    var flags: Set<String> = []
    var index = 0
    let aliases = ["-m": "--model", "-i": "--input"]
    while index < arguments.count {
        let key = aliases[arguments[index]] ?? arguments[index]
        if key == "--serve" {
            flags.insert("--serve")
            index += 1
            continue
        }
        guard key.hasPrefix("--"), index + 1 < arguments.count else {
            throw Failure(message: "Unexpected argument: \(arguments[index])")
        }
        values[key] = arguments[index + 1]
        index += 2
    }
    return (values, flags)
}

func deterministicStageRoot(for source: URL) -> URL {
    let digest = SHA256.hash(data: Data(source.path.utf8))
    let hash = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    let files = FileManager.default
    if let caches = files.urls(for: .cachesDirectory, in: .userDomainMask).first {
        let candidate = caches
            .appendingPathComponent("com.subtitlefactory.parakeet-coreml-stage", isDirectory: true)
            .appendingPathComponent(hash, isDirectory: true)
        if (try? files.createDirectory(at: candidate, withIntermediateDirectories: true)) != nil {
            return candidate
        }
    }
    return files.temporaryDirectory
        .appendingPathComponent("subtitle-factory-parakeet-coreml-stage", isDirectory: true)
        .appendingPathComponent(hash, isDirectory: true)
}

func ensureSymbolicLink(at link: URL, to destination: URL) throws {
    let files = FileManager.default
    let targetPath = destination.standardizedFileURL.path
    if let existing = try? files.destinationOfSymbolicLink(atPath: link.path),
        URL(fileURLWithPath: existing, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path
            == targetPath
    {
        return
    }
    if (try? files.attributesOfItem(atPath: link.path)) != nil {
        try? files.removeItem(at: link)
    }
    do {
        try files.createSymbolicLink(at: link, withDestinationURL: destination)
    } catch let error as NSError
        where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError
    {
        if let existing = try? files.destinationOfSymbolicLink(atPath: link.path),
            URL(fileURLWithPath: existing, relativeTo: link.deletingLastPathComponent()).standardizedFileURL.path
                == targetPath
        {
            return
        }
        throw error
    }
}

/// Builds a deterministic private `<cache>/<hash>/parakeet-tdt-0.6b-v3-coreml/`
/// folder containing symlinks to the real model entries so Core ML keeps its
/// compiled ANE cache warm across runs while isolating the source directory.
func stageModel(from source: URL) throws -> (root: URL, repo: URL) {
    let files = FileManager.default
    var isDirectory: ObjCBool = false
    for entry in modelEntries {
        guard files.fileExists(atPath: source.appendingPathComponent(entry).path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else { throw Failure(message: "Model entry missing: \(entry)") }
    }
    guard let vocabulary = vocabularyNames.map({ source.appendingPathComponent($0) })
        .first(where: { files.fileExists(atPath: $0.path) })
    else { throw Failure(message: "Model vocabulary missing: parakeet_vocab.json") }

    let root = deterministicStageRoot(for: source)
    let repo = root.appendingPathComponent(modelFolderName, isDirectory: true)
    try files.createDirectory(at: repo, withIntermediateDirectories: true)
    for entry in modelEntries {
        try ensureSymbolicLink(
            at: repo.appendingPathComponent(entry), to: source.appendingPathComponent(entry))
    }
    for name in vocabularyNames {
        try ensureSymbolicLink(at: repo.appendingPathComponent(name), to: vocabulary)
    }
    return (root, repo)
}

func transcribeOne(
    models: AsrModels,
    inputPath: String,
    outputPath: String,
    outputFilename: String?,
    formats: Set<String>,
    requestId: String?
) async throws {
    let input = URL(fileURLWithPath: inputPath).standardizedFileURL
    guard FileManager.default.isReadableFile(atPath: input.path) else {
        throw Failure(message: "Input audio not readable")
    }
    let outputDirectory = URL(fileURLWithPath: outputPath).standardizedFileURL
    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    let baseName = outputFilename ?? input.deletingPathExtension().lastPathComponent

    func tagged(_ payload: [String: Any]) -> [String: Any] {
        var copy = payload
        if let requestId {
            copy["id"] = requestId
        }
        return copy
    }

    let manager = AsrManager(config: .default)
    try await manager.initialize(models: models)

    let progress = await manager.transcriptionProgressStream
    let progressTask = Task {
        var last = -1
        do {
            for try await value in progress {
                let percent = max(0, min(99, Int(value * 100)))
                if percent != last {
                    last = percent
                    emit(tagged(["status": "progress", "progress": percent]))
                }
            }
        } catch {}
    }
    defer { progressTask.cancel() }

    let result = try await manager.transcribe(input, source: .system)
    progressTask.cancel()

    var resultPath = outputDirectory.appendingPathComponent("\(baseName).json")
    if formats.contains("json") {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(result).write(to: resultPath, options: .atomic)
    }
    if formats.contains("txt") {
        let textPath = outputDirectory.appendingPathComponent("\(baseName).txt")
        try result.text.write(to: textPath, atomically: true, encoding: .utf8)
        if !formats.contains("json") { resultPath = textPath }
    }
    emit(tagged(["status": "progress", "progress": 100]))
    emit(tagged(["status": "success", "result": resultPath.path]))
}

func run() async throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    if arguments.contains("-h") || arguments.contains("--help") { print(usage); return }
    if arguments.contains("--version") { print(toolVersion); return }

    let parsed = try parseArguments(arguments)
    let options = parsed.values
    let serveMode = parsed.flags.contains("--serve")
    guard let modelPath = options["--model"] else {
        throw Failure(message: "--model is required\n\n\(usage)")
    }

    // Never let FluidAudio's self-healing download reach the network.
    ModelRegistry.baseURL = "http://127.0.0.1:9"
    let staged = try stageModel(from: URL(fileURLWithPath: modelPath).resolvingSymlinksInPath())

    if !serveMode {
        emit(["status": "progress", "progress": 0, "message": "loading model"])
    }
    let models = try await AsrModels.load(from: staged.repo, version: .v3)

    if serveMode {
        emit(["status": "ready"])
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if trimmed == "__QUIT__" { break }

            var reqId: String? = nil
            do {
                guard let data = trimmed.data(using: .utf8),
                      let req = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                else {
                    throw Failure(message: "Invalid JSON request")
                }
                reqId = req["id"] as? String
                guard let inputPath = req["input"] as? String,
                      let outputDir = req["output_dir"] as? String
                else {
                    throw Failure(message: "Missing input or output_dir")
                }
                let outputFilename = req["output_filename"] as? String
                let rawFmt = (req["output_format"] as? String) ?? "json"
                let formats = Set(rawFmt.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                guard formats.isSubset(of: ["json", "txt"]), !formats.isEmpty else {
                    throw Failure(message: "Unsupported output_format: \(rawFmt)")
                }
                try await transcribeOne(
                    models: models,
                    inputPath: inputPath,
                    outputPath: outputDir,
                    outputFilename: outputFilename,
                    formats: formats,
                    requestId: reqId
                )
            } catch let failure as Failure {
                var evt: [String: Any] = ["status": "error", "message": failure.message]
                if let reqId { evt["id"] = reqId }
                emit(evt)
            } catch {
                var evt: [String: Any] = ["status": "error", "message": error.localizedDescription]
                if let reqId { evt["id"] = reqId }
                emit(evt)
            }
        }
        return
    }

    guard let inputPath = options["--input"], let outputPath = options["--output-dir"] else {
        throw Failure(message: "--model, --input and --output-dir are required\n\n\(usage)")
    }
    let formats = Set((options["--output-format"] ?? "json").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    guard formats.isSubset(of: ["json", "txt"]), !formats.isEmpty else {
        throw Failure(message: "Unsupported --output-format: \(options["--output-format"] ?? "")")
    }

    try await transcribeOne(
        models: models,
        inputPath: inputPath,
        outputPath: outputPath,
        outputFilename: options["--output-filename"],
        formats: formats,
        requestId: nil
    )
}

do {
    try await run()
} catch let failure as Failure {
    FileHandle.standardError.write(Data("error: \(failure.message)\n".utf8))
    emit(["status": "error", "message": failure.message])
    exit(1)
} catch {
    FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
    emit(["status": "error", "message": error.localizedDescription])
    exit(1)
}
