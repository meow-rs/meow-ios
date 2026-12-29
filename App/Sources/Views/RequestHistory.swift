import Foundation
import Observation

/// One observed flow or an HTTP exchange that lived between two polls.
struct RequestRow: Identifiable, Hashable {
    let id: String
    let connection: Connection?
    let started: Date
    var lastSeen: Date?
    var session: UUID?
    var entries: [HTTPCapture.Entry] = []

    var address: String {
        guard let connection else { return entries.first?.authority ?? "—" }
        let meta = connection.metadata
        let host = meta.flatMap { $0.host.isEmpty ? $0.destinationIP : $0.host } ?? connection.rule
        guard let port = meta?.destinationPort, !port.isEmpty else { return host }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        let meta = connection?.metadata
        let values = [address, meta?.destinationIP, meta?.process, meta?.sniffHost]
        return values.contains { $0?.localizedCaseInsensitiveContains(query) == true }
            || entries.contains { $0.displayURL.localizedCaseInsensitiveContains(query) }
    }
}

/// Shared by the list and detail pages. Navigation stops polling, but preserves
/// both the last sample and its timestamp for the next visit.
@MainActor
@Observable
final class RequestHistory {
    private(set) var active: [RequestRow] = []
    private(set) var recent: [RequestRow] = []
    private(set) var rows: [RequestRow] = []
    private(set) var capture: HTTPCapture?
    private(set) var busy = false
    private(set) var captureFailed = false

    private(set) var sampledAt = Date.distantPast
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var captureRevision = 0
    @ObservationIgnored private var hidden: Set<Int> = []
    #if targetEnvironment(simulator)
        @ObservationIgnored private var closedMocks: Set<String> = []
    #endif

    var running: Bool { capture != nil && capture?.stopped == nil }

    @discardableResult
    func refresh(api: MeowAPI) async throws -> [Connection] {
        let ticket = revision
        do {
            var connections = try await api.getConnections().connections ?? []
            try Task.checkCancellation()
            #if targetEnvironment(simulator)
                connections.removeAll { closedMocks.contains($0.id) }
            #endif
            if revision == ticket { receive(connections) }
            return active.compactMap(\.connection)
        } catch let error as URLError {
            if revision == ticket, !Task.isCancelled, error.code != .cancelled {
                receive([])
            }
            throw error
        }
    }

    func receive(_ connections: [Connection], at now: Date = .now) {
        let previous = Dictionary(uniqueKeysWithValues: active.map { ($0.id, $0.started) })
        let next = connections.map { connection in
            RequestRow(id: connection.id, connection: connection,
                       started: previous[connection.id] ?? connection.startDate ?? .distantPast)
        }
        let ids = Set(next.map(\.id))
        let vanished = active.filter { !ids.contains($0.id) }.map { row in
            var closed = row
            closed.lastSeen = sampledAt
            return closed
        }
        recent = Array((vanished + recent.filter { !ids.contains($0.id) }).prefix(200))
        active = next.sorted(by: Self.newest)
        sampledAt = now
        rebuild()
    }

    func close(id: String? = nil) {
        revision += 1
        #if targetEnvironment(simulator)
            closedMocks.formUnion(active.filter { id == nil || $0.id == id }.map(\.id))
        #endif
        receive(active.filter { id != nil && $0.id != id }.compactMap(\.connection), at: sampledAt)
    }

    func clearClosed() {
        hidden.formUnion(rows.filter { $0.lastSeen != nil }.flatMap { $0.entries.map(\.index) })
        recent.removeAll()
        rebuild()
    }

    func disconnect() {
        revision += 1
        captureRevision += 1
        #if targetEnvironment(simulator)
            closedMocks.removeAll()
        #endif
        receive([])
        updateCapture(nil)
    }

    private static func newest(_ lhs: RequestRow, _ rhs: RequestRow) -> Bool {
        if lhs.started == rhs.started { return lhs.id < rhs.id }
        return lhs.started > rhs.started
    }

    /// The core's request_id belongs to scripts, not /connections. Only group
    /// exchanges for a unique observed TCP endpoint spanning that instant.
    /// Keep ambiguous exchanges and short-lived requests visible on their own.
    private func rebuild() {
        var result = active + recent
        if let capture {
            let tcp = result.indices.filter { result[$0].connection?.metadata?.network.lowercased() == "tcp" }
            let byAddress = Dictionary(grouping: tcp) { result[$0].address.lowercased() }
            for entry in capture.entries.reversed() where !hidden.contains(entry.index) {
                let matches = byAddress[entry.authority.lowercased(), default: []].filter {
                    result[$0].started <= entry.date && entry.date <= (result[$0].lastSeen ?? sampledAt)
                }
                if matches.count == 1, let index = matches.first {
                    result[index].entries.append(entry)
                } else {
                    let end = entry.date.addingTimeInterval(Double(entry.elapsedMs) / 1000)
                    result.append(RequestRow(
                        id: "\(capture.id)-\(entry.index)", connection: nil, started: entry.date,
                        lastSeen: entry.complete || !running ? end : nil, session: capture.id, entries: [entry],
                    ))
                }
            }
        }
        rows = result.sorted(by: Self.newest)
    }

    func updateCapture(_ current: HTTPCapture?) {
        if current?.id != capture?.id { hidden.removeAll() }
        capture = current
        captureFailed = false
        rebuild()
    }

    func perform(_ command: MeowAPI.CaptureCommand, api: MeowAPI) async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        captureRevision += 1
        let ticket = captureRevision
        let updated = try await request(command, api: api)
        guard ticket == captureRevision else { return }
        updateCapture(updated)
    }

    func pollCapture(api: MeowAPI) async {
        let ticket = captureRevision
        repeat {
            do {
                let current = try await request(.current, api: api)
                guard !Task.isCancelled, ticket == captureRevision else { return }
                updateCapture(current)
            } catch {
                guard !Task.isCancelled, ticket == captureRevision else { return }
                captureFailed = true
            }
            guard running || captureFailed else { return }
            try? await Task.sleep(for: .seconds(captureFailed ? 3 : 1))
        } while !Task.isCancelled
    }

    private func request(_ command: MeowAPI.CaptureCommand, api: MeowAPI) async throws -> HTTPCapture? {
        #if targetEnvironment(simulator)
            MeowAPI.mockCapture(command, current: capture)
        #else
            try await api.capture(command)
        #endif
    }
}
