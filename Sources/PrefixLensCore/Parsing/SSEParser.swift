import Foundation

/// Parsed Server-Sent Event frame.
public struct SSEEvent: Sendable, Equatable {
    public let event: String?
    public let data: String
    public let id: String?

    public init(event: String? = nil, data: String, id: String? = nil) {
        self.event = event
        self.data = data
        self.id = id
    }
}

/// Incremental, UTF-8-safe Server-Sent Events (SSE) parser handling `\n`, `\r\n`, and `\r` across chunk splits.
public struct SSEParser: Sendable {
    private var buffer = Data()
    private var currentEventName: String?
    private var currentDataLines: [String] = []
    private var currentID: String?

    public init() {}

    /// Feeds an incoming raw byte chunk and returns any complete SSE events decoded so far.
    public mutating func feed(_ chunk: Data) -> [SSEEvent] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        return drainCompleteLines(isFinal: false)
    }

    /// Flushes any trailing incomplete line or buffered event at stream end.
    public mutating func finish() -> [SSEEvent] {
        var events = drainCompleteLines(isFinal: true)
        if !currentDataLines.isEmpty || currentEventName != nil {
            events.append(flushEvent())
        }
        return events
    }

    private mutating func drainCompleteLines(isFinal: Bool) -> [SSEEvent] {
        var emitted: [SSEEvent] = []
        var lineStart = buffer.startIndex
        var cursor = buffer.startIndex

        while cursor < buffer.endIndex {
            let byte = buffer[cursor]
            if byte == 0x0A { // \n
                let lineData = buffer[lineStart..<cursor]
                if let event = processLine(lineData) {
                    emitted.append(event)
                }
                cursor = buffer.index(after: cursor)
                lineStart = cursor
            } else if byte == 0x0D { // \r
                let next = buffer.index(after: cursor)
                if next == buffer.endIndex && !isFinal {
                    // Wait for the next chunk to disambiguate `\r` vs `\r\n`.
                    break
                }
                let lineData = buffer[lineStart..<cursor]
                if let event = processLine(lineData) {
                    emitted.append(event)
                }
                if next < buffer.endIndex && buffer[next] == 0x0A {
                    cursor = buffer.index(after: next)
                } else {
                    cursor = next
                }
                lineStart = cursor
            } else {
                cursor = buffer.index(after: cursor)
            }
        }

        if lineStart > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<lineStart)
        }

        if isFinal && !buffer.isEmpty {
            if let event = processLine(buffer) {
                emitted.append(event)
            }
            buffer.removeAll(keepingCapacity: false)
        }

        return emitted
    }

    private mutating func processLine(_ lineBytes: Data.SubSequence) -> SSEEvent? {
        // Strip optional UTF-8 BOM if present at stream start.
        var line = String(decoding: lineBytes, as: UTF8.self)
        if line.hasPrefix("\u{FEFF}") {
            line.removeFirst()
        }

        if line.isEmpty {
            guard !currentDataLines.isEmpty else {
                currentEventName = nil
                currentID = nil
                return nil
            }
            return flushEvent()
        }

        if line.hasPrefix(":") {
            // SSE comment / keepalive ping
            return nil
        }

        let field: String
        let value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            var afterColon = line.index(after: colonIndex)
            if afterColon < line.endIndex && line[afterColon] == " " {
                afterColon = line.index(after: afterColon)
            }
            value = String(line[afterColon...])
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            currentEventName = value
        case "data":
            currentDataLines.append(value)
        case "id":
            if !value.contains("\0") {
                currentID = value
            }
        default:
            break
        }
        return nil
    }

    private mutating func flushEvent() -> SSEEvent {
        let event = SSEEvent(
            event: currentEventName,
            data: currentDataLines.joined(separator: "\n"),
            id: currentID
        )
        currentEventName = nil
        currentDataLines.removeAll(keepingCapacity: true)
        currentID = nil
        return event
    }
}
