import MeowModels
import SwiftUI

struct ConnectionsView: View {
    @Environment(MeowAPI.self) private var api
    @Environment(RequestHistory.self) private var history
    @Environment(VpnManager.self) private var vpn
    @Environment(\.scenePhase) private var scene
    @State private var selected: RequestRow?
    @State private var query = ""
    @State private var errorMessage: String?
    @State private var confirmClose = false
    @State private var confirmClear = false

    var body: some View {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = history.rows.filter { $0.matches(filter) }
        List(visible) { row in
            Button { selected = row } label: {
                RequestLabel(row: row, until: row.lastSeen ?? history.sampledAt)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("connections.row.\(row.id.identifierSlug)")
        }
        .listStyle(.plain)
        .overlay {
            if history.rows.isEmpty {
                ContentUnavailableView(
                    "connections.empty.title",
                    systemImage: "arrow.left.arrow.right",
                    description: Text("connections.empty.description"),
                )
                .accessibilityIdentifier("connections.emptyState")
            } else if visible.isEmpty {
                ContentUnavailableView.search(text: query)
                    .accessibilityIdentifier("connections.emptySearch")
            }
        }
        .safeAreaInset(edge: .top) {
            if let errorMessage {
                ErrorBanner(
                    message: errorMessage,
                    accessibilityLabel: Text("a11y.connections.errorBanner \(errorMessage)"),
                    identifier: "connections.errorBanner",
                )
            }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
        .navigationTitle("utility.nav.requests")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { actions }
        .confirmationDialog("connections.toolbar.closeAll", isPresented: $confirmClose) {
            Button("connections.toolbar.closeAll", role: .destructive) {
                Task {
                    do {
                        try await api.closeAllConnections()
                        history.close()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
        }
        .confirmationDialog("connections.clearClosed", isPresented: $confirmClear) {
            Button("connections.clearClosed", role: .destructive) { history.clearClosed() }
        }
        .navigationDestination(item: $selected) { row in
            if let connection = row.connection {
                ConnectionDetailView(model: ConnectionDetailModel(
                    connection: connection, lastSeen: row.lastSeen, api: api, history: history,
                ))
            } else if let entry = row.entries.first, let session = row.session {
                HTTPEntryDetail(session: session, index: entry.index)
            }
        }
        .observeCapture()
        .task(id: scene == .active && vpn.stage == .connected) {
            guard scene == .active, vpn.stage == .connected else { return }
            await poll()
        }
    }

    @ToolbarContentBuilder
    private var actions: some ToolbarContent {
        let hasClosed = history.rows.contains { $0.lastSeen != nil }
        if !history.active.isEmpty || hasClosed {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if !history.active.isEmpty {
                        Button("connections.toolbar.closeAll", systemImage: "xmark.circle", role: .destructive) {
                            confirmClose = true
                        }
                        .accessibilityIdentifier("connections.toolbar.closeAll")
                    }
                    if hasClosed {
                        Button("connections.clearClosed", systemImage: "trash") { confirmClear = true }
                            .accessibilityIdentifier("connections.clearClosed")
                    }
                } label: {
                    Label("connectionDetail.more", systemImage: "ellipsis.circle")
                }
                .accessibilityIdentifier("connections.menu")
            }
        }
    }

    private func poll() async {
        while !Task.isCancelled {
            do {
                try await history.refresh(api: api)
                errorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

private struct RequestLabel: View {
    let row: RequestRow
    let until: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(row.address)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let lastSeen = row.lastSeen {
                    let time = lastSeen.formatted(date: .omitted, time: .standard)
                    Text("connections.closedAt \(time)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Text("connectionDetail.active").font(.caption).foregroundStyle(AppTheme.connected)
                }
            }
            if let entry = row.entries.first {
                HTTPEntryLabel(entry: entry)
            }
            if let connection = row.connection {
                traffic(connection)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private func traffic(_ connection: Connection) -> some View {
        let up = ByteCountFormatter.string(fromByteCount: connection.upload, countStyle: .binary)
        let down = ByteCountFormatter.string(fromByteCount: connection.download, countStyle: .binary)
        let route = [connection.metadata?.process ?? "", connection.chains.reversed().joined(separator: " → ")]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        return VStack(alignment: .leading, spacing: 4) {
            if !route.isEmpty {
                Text(route).lineLimit(1)
            }
            HStack(spacing: 12) {
                Text("↑ \(up)").accessibilityLabel(Text("a11y.connections.row.upload \(up)"))
                Text("↓ \(down)").accessibilityLabel(Text("a11y.connections.row.download \(down)"))
                if row.started != .distantPast {
                    let elapsed = until.timeIntervalSince(row.started)
                    Text(Duration.seconds(max(0, elapsed.rounded(.down))), format: .units(
                        allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2,
                    ))
                }
                Spacer()
                Text(connection.metadata?.network.uppercased() ?? "")
            }
            .font(.caption.monospacedDigit())
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
    }
}

struct HTTPEntryLabel: View {
    let entry: HTTPCapture.Entry

    var body: some View {
        HStack(spacing: 8) {
            Text(entry.method).fontWeight(.semibold)
            Text(entry.path).lineLimit(1).truncationMode(.middle).privacySensitive()
            Spacer(minLength: 0)
            if let status = entry.status {
                Text(verbatim: String(status))
                    .foregroundStyle(status >= 400 ? Color.red : AppTheme.connected)
            }
            Text(verbatim: "\(entry.elapsedMs) ms").foregroundStyle(.secondary)
        }
        .font(.subheadline.monospacedDigit())
    }
}

struct HTTPEntryDetail: View {
    let session: UUID
    let index: Int
    @Environment(RequestHistory.self) private var history

    var body: some View {
        Group {
            if let capture = history.capture, capture.id == session,
               let entry = capture.entries.first(where: { $0.index == index })
            {
                details(entry)
            } else {
                ContentUnavailableView("connections.empty.title", systemImage: "arrow.left.arrow.right")
            }
        }
        .observeCapture()
        .navigationTitle("http.detail")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func details(_ entry: HTTPCapture.Entry) -> some View {
        let pending = !entry.complete && history.running
        return List {
            Section {
                Text(entry.displayURL)
                    .textSelection(.enabled)
                    .privacySensitive()
                    .accessibilityIdentifier("http.detail.url")
            }
            Section {
                LabeledContent("http.method", value: entry.method)
                LabeledContent("connectionDetail.status", value: entry.status.map(String.init) ?? (pending ? "…" : "—"))
                LabeledContent("connectionDetail.duration", value: "\(entry.elapsedMs) ms")
                LabeledContent("connectionDetail.date") {
                    Text(entry.date, format: .dateTime.month().day().hour().minute().second())
                }
            }
        }
    }
}
