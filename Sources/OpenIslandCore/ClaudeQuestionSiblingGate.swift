import Foundation

public enum ClaudeQuestionSiblingGate {
    private static let maxTailBytes: UInt64 = 1_048_576
    private static let questionToolName = Data("AskUserQuestion".utf8)
    private static let newline: UInt8 = 0x0A

    public static func hasSiblingQuestion(transcriptPath: String, toolUseID: String) -> Bool {
        guard !transcriptPath.isEmpty, !toolUseID.isEmpty else { return false }

        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: transcriptPath))
            defer { try? handle.close() }

            let fileSize = try handle.seekToEnd()
            let offset = fileSize > maxTailBytes ? fileSize - maxTailBytes : 0
            try handle.seek(toOffset: offset)
            let data = try handle.readToEnd() ?? Data()
            guard !data.isEmpty else { return false }

            var start = data.startIndex
            if offset > 0 {
                guard let firstNewline = data.firstIndex(of: newline) else { return false }
                start = data.index(after: firstNewline)
            }
            return hasSiblingQuestion(in: data, from: start, toolUseID: toolUseID)
        } catch {
            return false
        }
    }

    /// Called on every PreToolUse. Decoding the whole 1 MB tail into a String and splitting it
    /// into lines dominated the island's CPU, so only the lines that contain the tool use ID or
    /// the question tool name are located at the byte level and decoded.
    private static func hasSiblingQuestion(in data: Data, from start: Data.Index, toolUseID: String) -> Bool {
        let toolUseIDBytes = Data(toolUseID.utf8)
        guard data.range(of: toolUseIDBytes, in: start..<data.endIndex) != nil else { return false }

        var targetMessageID: String?
        var toolUsesByMessageID: [String: [String]] = [:]

        for line in candidateLines(in: data, from: start, needles: [toolUseIDBytes, questionToolName]) {
            guard let object = try? JSONSerialization.jsonObject(with: data[line]) as? [String: Any],
                  object["type"] as? String == "assistant",
                  let message = object["message"] as? [String: Any],
                  let messageID = message["id"] as? String,
                  let content = message["content"] as? [Any] else {
                continue
            }

            for item in content {
                guard let block = item as? [String: Any],
                      block["type"] as? String == "tool_use",
                      let name = block["name"] as? String else {
                    continue
                }
                toolUsesByMessageID[messageID, default: []].append(name)
                if block["id"] as? String == toolUseID {
                    targetMessageID = messageID
                }
            }
        }

        guard let targetMessageID else { return false }
        return toolUsesByMessageID[targetMessageID]?.contains("AskUserQuestion") == true
    }

    /// Non-empty lines (newline excluded) that contain any needle, in file order, each once.
    private static func candidateLines(in data: Data, from start: Data.Index, needles: [Data]) -> [Range<Data.Index>] {
        var lineStarts = Set<Data.Index>()
        var lines: [Range<Data.Index>] = []

        for needle in needles {
            var searchFrom = start
            while searchFrom < data.endIndex,
                  let hit = data.range(of: needle, in: searchFrom..<data.endIndex) {
                let lineStart = data[start..<hit.lowerBound].lastIndex(of: newline).map { data.index(after: $0) } ?? start
                let lineEnd = data[hit.upperBound..<data.endIndex].firstIndex(of: newline) ?? data.endIndex
                if lineStarts.insert(lineStart).inserted, lineStart < lineEnd {
                    lines.append(lineStart..<lineEnd)
                }
                searchFrom = lineEnd
            }
        }

        return lines.sorted { $0.lowerBound < $1.lowerBound }
    }
}
