import CryptoKit
import Darwin
import Foundation

struct MarkedLocalScript: Equatable {
    let id: String
    let command: String
    let isComplete: Bool

    var displayCommand: String {
        var sanitized = ""
        for scalar in command.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator:
                if scalar == "\n" || scalar == "\t" {
                    sanitized.unicodeScalars.append(scalar)
                } else {
                    sanitized += "\\u{\(String(scalar.value, radix: 16))}"
                }
            default:
                sanitized.unicodeScalars.append(scalar)
            }
        }
        return sanitized
    }
}

struct LocalScriptResult {
    let exitCode: Int32
    let output: String
    let timedOut: Bool

    var succeeded: Bool { !timedOut && exitCode == 0 }
}

func localScriptHash(_ command: String) -> String {
    let digest = SHA256.hash(data: Data(command.utf8))
    return digest.map { String(format: "%02x", $0) }.joined()
}

func extractMarkedLocalScript(from text: String) -> MarkedLocalScript? {
    let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    guard let firstIndex = lines.firstIndex(where: {
        let trimmed = $0.trimmingCharacters(in: .whitespaces)
        return trimmed == "# gemini-ax:run" || trimmed.hasPrefix("# gemini-ax:run ")
    }) else {
        return nil
    }
    var bodyLines = Array(lines[(firstIndex + 1)...])
    var isComplete = false
    if let endIndex = bodyLines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "# gemini-ax:end" }) {
        bodyLines = Array(bodyLines[..<endIndex])
        isComplete = true
    }
    let hasExecutableLine = bodyLines.contains { line in
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return !trimmed.isEmpty && !trimmed.hasPrefix("#")
    }
    guard hasExecutableLine else { return nil }
    let command = bodyLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    guard !command.isEmpty else { return nil }
    return MarkedLocalScript(id: localScriptHash(command), command: command, isComplete: isComplete)
}

func extractMarkedLocalScripts(fromMarkdown markdown: String) -> [MarkedLocalScript] {
    let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var scripts: [MarkedLocalScript] = []
    var seenIDs: Set<String> = []
    var inFence = false
    var fenceBuffer: [String] = []

    for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("```") {
            if inFence {
                let block = fenceBuffer.joined(separator: "\n")
                if let script = extractMarkedLocalScript(from: block),
                   seenIDs.insert(script.id).inserted {
                    scripts.append(script)
                }
                fenceBuffer.removeAll()
                inFence = false
            } else {
                inFence = true
                fenceBuffer.removeAll()
            }
        } else if inFence {
            fenceBuffer.append(line)
        }
    }
    if inFence, !fenceBuffer.isEmpty {
        let block = fenceBuffer.joined(separator: "\n")
        if let script = extractMarkedLocalScript(from: block),
           seenIDs.insert(script.id).inserted {
            scripts.append(script)
        }
    }
    if !scripts.isEmpty { return scripts }

    var index = 0
    while index < lines.count {
        let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
        if trimmed == "# gemini-ax:run" || trimmed.hasPrefix("# gemini-ax:run ") {
            var end = index + 1
            var foundEnd = false
            while end < lines.count {
                if lines[end].trimmingCharacters(in: .whitespaces) == "# gemini-ax:end" {
                    let block = lines[index...end].joined(separator: "\n")
                    if let script = extractMarkedLocalScript(from: block),
                       seenIDs.insert(script.id).inserted {
                        scripts.append(script)
                    }
                    index = end
                    foundEnd = true
                    break
                }
                end += 1
            }
            if !foundEnd {
                let block = lines[index..<lines.count].joined(separator: "\n")
                if let script = extractMarkedLocalScript(from: block),
                   seenIDs.insert(script.id).inserted {
                    scripts.append(script)
                }
                break
            }
        }
        index += 1
    }
    return scripts
}

struct LocalScriptRules: Codable, Equatable {
    static let iterationLimitChoices: [Int] = [5, 10, 25, 50, 0] // 0 == unlimited rounds

    var version: Int = 1
    var enabled: Bool = true
    var sendFeedbackByDefault: Bool = true
    var autoApproveNonHighRisk: Bool = false
    var allowAllIncludingHighRisk: Bool = false
    var maxAutoIterations: Int = 10
    var allowedCommands: [String] = []

    enum CodingKeys: String, CodingKey {
        case version
        case enabled
        case sendFeedbackByDefault
        case autoApproveNonHighRisk
        case allowAllIncludingHighRisk
        case maxAutoIterations
        case allowedCommands
    }

    init(
        version: Int = 1,
        enabled: Bool = true,
        sendFeedbackByDefault: Bool = true,
        autoApproveNonHighRisk: Bool = false,
        allowAllIncludingHighRisk: Bool = false,
        maxAutoIterations: Int = 10,
        allowedCommands: [String] = []
    ) {
        self.version = version
        self.enabled = enabled
        self.sendFeedbackByDefault = sendFeedbackByDefault
        self.autoApproveNonHighRisk = autoApproveNonHighRisk
        self.allowAllIncludingHighRisk = allowAllIncludingHighRisk
        self.maxAutoIterations = maxAutoIterations
        self.allowedCommands = allowedCommands
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 1
        self.enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.sendFeedbackByDefault = try container.decodeIfPresent(Bool.self, forKey: .sendFeedbackByDefault) ?? true
        self.autoApproveNonHighRisk = try container.decodeIfPresent(Bool.self, forKey: .autoApproveNonHighRisk) ?? false
        self.allowAllIncludingHighRisk = try container.decodeIfPresent(Bool.self, forKey: .allowAllIncludingHighRisk) ?? false
        self.maxAutoIterations = try container.decodeIfPresent(Int.self, forKey: .maxAutoIterations) ?? 10
        self.allowedCommands = try container.decodeIfPresent([String].self, forKey: .allowedCommands) ?? []
    }

    static var fileURL: URL {
        AppLog.directory.appendingPathComponent("script-rules.json")
    }

    private static let highRiskPatterns: [String] = [
        #"(?:^|\s|[;&|])sudo(?:\s|$)"#,
        #"rm\s+-[a-zA-Z]*r[a-zA-Z]*f?[a-zA-Z]*\s+(?:/|~|\$HOME)(?:\s|$|/)"#,
        #"git\s+push\s+.*(?:--force|-f)(?:\s|$)"#,
        #"git\s+reset\s+--hard"#,
        #"git\s+clean\s+-[a-zA-Z]*f"#,
        #"(?:mkfs|diskutil\s+erase|csrutil)"#,
        #"chmod\s+-R\s+777"#,
        #"(?:curl|wget)\s+[^|\n]+\|\s*(?:sh|bash|zsh|python)"#,
    ]

    static func isHighRisk(_ command: String) -> Bool {
        for pattern in highRiskPatterns {
            if command.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                return true
            }
        }
        return false
    }

    func allowsAutomatically(_ command: String) -> Bool {
        guard enabled else { return false }
        if allowAllIncludingHighRisk {
            return true
        }
        guard !Self.isHighRisk(command) else { return false }
        return autoApproveNonHighRisk || allowedCommands.contains(command)
    }

    @discardableResult
    mutating func rememberCommand(_ command: String) -> Bool {
        guard allowAllIncludingHighRisk || !Self.isHighRisk(command) else { return false }
        if !allowedCommands.contains(command) {
            allowedCommands.append(command)
            allowedCommands.sort()
        }
        return true
    }

    static func loadOrCreate(at url: URL = fileURL) -> LocalScriptRules {
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(LocalScriptRules.self, from: data),
           decoded.version == 1 {
            return decoded
        }
        let initial = LocalScriptRules()
        try? initial.save(to: url)
        return initial
    }

    func save(to url: URL = fileURL) throws {
        let directory = url.deletingLastPathComponent()
        try withPrivateDirectoryLock(directory) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            var data = try encoder.encode(self)
            data.append(0x0A)
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

enum LocalScriptRunner {
    static var logFileURL: URL {
        AppLog.directory.appendingPathComponent("last-script-run.log")
    }

    static func run(_ command: String, timeout: TimeInterval = 180) async -> LocalScriptResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = executeSync(command, timeout: timeout)
                saveLog(command: command, result: result)
                continuation.resume(returning: result)
            }
        }
    }

    private static func executeSync(_ command: String, timeout: TimeInterval) -> LocalScriptResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-lc", command]

        var env = ProcessInfo.processInfo.environment
        let extraPaths = "/opt/homebrew/bin:/opt/homebrew/Caskroom/miniforge/base/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existing = env["PATH"], !existing.isEmpty {
            env["PATH"] = "\(extraPaths):\(existing)"
        } else {
            env["PATH"] = extraPaths
        }
        process.environment = env

        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            return LocalScriptResult(
                exitCode: -1,
                output: tr(
                    "Failed to launch /bin/zsh: \(error.localizedDescription)",
                    "无法启动 /bin/zsh：\(error.localizedDescription)"
                ),
                timedOut: false
            )
        }

        let outputQueue = DispatchQueue(label: "GeminiAutoApprover.script-output")
        var collected = Data()
        let reader = DispatchGroup()
        reader.enter()
        outputQueue.async {
            collected = pipe.fileHandleForReading.readDataToEndOfFile()
            reader.leave()
        }

        let timedOut = done.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            _ = done.wait(timeout: .now() + 2)
        }
        _ = reader.wait(timeout: .now() + 2)
        try? pipe.fileHandleForReading.close()

        let text = String(decoding: collected.prefix(32_768), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return LocalScriptResult(exitCode: process.terminationStatus, output: text, timedOut: timedOut)
    }

    private static func saveLog(command: String, result: LocalScriptResult) {
        let timestamp = AppLog.formatTimestamp(Date())
        let status = result.timedOut ? "TIMEOUT" : "EXIT \(result.exitCode)"
        let emptyLabel = tr("(no output)", "(无输出)")
        let entry = """
        [\(timestamp)] \(status)
        --- COMMAND ---
        \(command)
        --- OUTPUT ---
        \(result.output.isEmpty ? emptyLabel : result.output)

        """
        try? withPrivateDirectoryLock(logFileURL.deletingLastPathComponent()) {
            try entry.data(using: .utf8)?.write(to: logFileURL, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: logFileURL.path)
        }
    }
}
