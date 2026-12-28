import Foundation

struct CaptureOptions: Codable, Sendable {
    var host = ""
    var keyword = ""
    var seconds = 180
    var limit = 100
    var maxBytes = 8 * 1024 * 1024
    var bodyBytes = 64 * 1024

    var isValid: Bool {
        (1 ... 3600).contains(seconds) && (1 ... 500).contains(limit)
            && (1024 ... 33_554_432).contains(maxBytes) && (0 ... 1_048_576).contains(bodyBytes)
            && host.utf8.count <= 253 && keyword.utf8.count <= 512
            && host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
            && keyword.rangeOfCharacter(from: .controlCharacters) == nil
    }
}

struct CaptureSession: Decodable, Identifiable, Sendable {
    let id: UUID
    let startedMs: Int64
    let options: CaptureOptions
    let stopped: String?
    let bytes: Int64
    let entries: [Entry]

    struct Entry: Decodable, Identifiable, Sendable {
        let index: Int
        let timeMs: Int64
        let method: String
        let url: String
        let status: Int?
        let elapsedMs: Int
        let complete: Bool
        let requestId: String?

        var id: Int { index }
    }
}

struct SavedCapture: Decodable, Identifiable, Sendable {
    let id: UUID
    let startedMs: Int64
    let count: Int
    let bytes: Int64
}

struct CaptureRecord: Decodable, Sendable {
    let request: Message
    let upstreamRequest: Message?
    let upstreamUrl: String?
    let originResponse: Message?
    let originStatus: Int?
    let response: Message?

    struct Message: Decodable, Sendable {
        let headers: [[String]]
        let bodyBase64: Data
        let bytes: Int64
        let truncated: Bool
        let complete: Bool

        var headerText: String {
            headers.map { $0.joined(separator: ": ") }.joined(separator: "\n")
        }
    }
}

struct CaptureScriptEvent: Decodable, Identifiable, Sendable {
    struct Script: Decodable, Sendable {
        let name: String
    }

    let id: UInt64
    let requestId: String?
    let script: Script?
    let phase: String
    let result: String
    let durationUs: Int

    var description: String {
        [phase, script?.name, result, "\(durationUs) µs"].compactMap(\.self).joined(separator: " · ")
    }
}

/// Both live and archived sessions may have the same UUID. Always address
/// records and destructive actions in the namespace the user is inspecting.
struct CaptureLocation: Hashable, Sendable {
    let id: UUID
    let saved: Bool

    var path: String {
        let prefix = saved ? "/capture/saved" : "/capture"
        return "\(prefix)/\(id.uuidString.lowercased())"
    }
}

extension MeowAPI {
    private func captureJSON<T: Decodable>(
        _ path: String, method: String = "GET", body: Data? = nil,
    ) async throws -> T {
        let data = try await captureRequest(path, method: method, body: body)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    func currentCapture() async throws -> CaptureSession? {
        try await captureJSON("/capture")
    }

    func startCapture(_ options: CaptureOptions) async throws -> CaptureSession {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return try await captureJSON("/capture", method: "POST", body: encoder.encode(options))
    }

    func stopCapture(_ id: UUID) async throws -> CaptureSession {
        try await captureJSON("/capture/\(id)/stop", method: "POST")
    }

    func saveCapture(_ id: UUID) async throws {
        _ = try await captureRequest("/capture/\(id)/save", method: "POST")
    }

    func deleteCapture(_ location: CaptureLocation) async throws {
        _ = try await captureRequest(location.path, method: "DELETE")
    }

    func savedCaptures() async throws -> [SavedCapture] {
        try await captureJSON("/capture/saved")
    }

    func savedCapture(_ id: UUID) async throws -> CaptureSession {
        try await captureJSON("/capture/saved/\(id)")
    }

    func captureRecord(at location: CaptureLocation, index: Int) async throws -> CaptureRecord {
        try await captureJSON("\(location.path)/\(index)")
    }

    func captureEvents(for requestId: String) async throws -> [CaptureScriptEvent] {
        let events: [CaptureScriptEvent] = try await captureJSON("/scripts/logs")
        return events.filter { $0.requestId == requestId }
    }

    /// Write one controller record per line. Keep the previous file intact
    /// if the user disconnects or the session disappears during export.
    func exportCapture(_ session: CaptureSession, saved: Bool, to destination: URL) async throws {
        guard session.stopped != nil else { throw MeowAPIError.malformed }
        let location = CaptureLocation(id: session.id, saved: saved)
        let files = FileManager.default
        let folder = try files.url(
            for: .itemReplacementDirectory, in: .userDomainMask,
            appropriateFor: destination, create: true,
        )
        defer { try? files.removeItem(at: folder) }
        let temp = folder.appending(path: "capture.ndjson")
        guard files.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let file = try FileHandle(forWritingTo: temp)
        do {
            for entry in session.entries {
                try Task.checkCancellation()
                var line = try await captureRequest("\(location.path)/\(entry.index)")
                line.append(0x0A)
                try file.write(contentsOf: line)
            }
            try file.close()
        } catch {
            try? file.close()
            throw error
        }
        try Task.checkCancellation()
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: temp, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: temp, to: destination)
        }
    }
}
