import MeowModels
import SwiftUI
import UniformTypeIdentifiers

struct HTTPCapturePage: View {
    @Environment(MacController.self) private var controller

    var body: some View {
        Group {
            if controller.isConnected {
                CaptureBrowser(api: controller.appModel.meowAPI)
                    .id(controller.appModel.replayGeneration)
            } else {
                EngineOfflineView(message: "Connect to record requests or inspect saved captures.")
            }
        }
        .navigationTitle("HTTP Capture")
    }
}

private struct CaptureBrowser: View {
    let api: MeowAPI
    @State private var current: CaptureSession?
    @State private var archive: CaptureSession?
    @State private var saved: [SavedCapture] = []
    @State private var ready = false
    @State private var showOptions = false
    @State private var pendingDelete: CaptureLocation?
    @State private var operation: Task<Void, Never>?
    @State private var revision = 0
    @State private var errorMessage: String?
    @State private var refreshError: String?

    private var visible: CaptureSession? { archive ?? current }

    var body: some View {
        VStack(spacing: 12) {
            controls
                .disabled(operation != nil)
            if let refreshError {
                Text(refreshError).foregroundStyle(MacTheme.danger)
            }
            if let session = visible {
                let location = CaptureLocation(id: session.id, saved: archive != nil)
                CaptureTable(api: api, session: session, location: location)
                    .id(location)
            } else if ready {
                ContentUnavailableView {
                    Label("No Current Capture", systemImage: "doc.text.magnifyingglass")
                } description: {
                    Text(proxyHint)
                } actions: {
                    Button("New Capture…") { showOptions = true }
                        .buttonStyle(.borderedProminent)
                        .disabled(operation != nil)
                }
            } else if refreshError == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(16)
        .task { await observe() }
        .onDisappear { operation?.cancel() }
        .sheet(isPresented: $showOptions) {
            CaptureOptionsSheet(current: current?.options) { options in
                perform {
                    current = try await api.startCapture(options)
                    archive = nil
                }
            }
        }
        .confirmationDialog(
            pendingDelete?.saved == true ? "Delete this saved capture?" : "Clear the current capture?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete,
        ) { target in
            Button(target.saved ? "Delete" : "Clear", role: .destructive) {
                perform {
                    try await api.deleteCapture(target)
                    if target.saved {
                        archive = nil
                        saved.removeAll { $0.id == target.id }
                    } else {
                        current = nil
                    }
                }
            }
        }
        .alert("HTTP Capture", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } },
        )) {
            Button("OK") {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var proxyHint: String {
        let port = Preferences.load(from: AppGroup.defaults).mixedPort
        return "Send HTTP through the mixed proxy on 127.0.0.1:\(port). "
            + "HTTPS requires a matching MITM rule and a trusted CA."
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Menu {
                Button("Current Capture") { archive = nil }
                Section("Saved on This Mac") {
                    ForEach(saved) { item in
                        let size = MacFormat.bytes(item.bytes)
                        Button("\(timestamp(item.startedMs)) · \(item.count) requests · \(size)") {
                            perform { archive = try await api.savedCapture(item.id) }
                        }
                    }
                }
            } label: {
                Label(archive == nil ? "Current" : "Saved", systemImage: "archivebox")
            }
            .fixedSize()
            .help("Switch between the current capture and saved captures")
            .disabled(saved.isEmpty && archive == nil)
            if let session = visible {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(session.entries.count) of \(session.options.limit) · \(MacFormat.bytes(session.bytes))")
                        .fontWeight(.medium).monospacedDigit()
                    let started = Date(timeIntervalSince1970: Double(session.startedMs) / 1000)
                    Text("\(status(session)) · \(started, format: MacFormat.clock)")
                        .foregroundStyle(MacTheme.secondaryInk).font(.caption)
                }
                .help("\(timestamp(session.startedMs))\n\(filters(session.options))")
            }
            Spacer()
            if operation != nil {
                ProgressView().controlSize(.small)
            }
            if let session = visible, session.stopped != nil {
                sessionActions(session)
            }
            if let current, current.stopped == nil {
                Button {
                    perform { self.current = try await api.stopCapture(current.id) }
                } label: {
                    Label("Stop Recording", systemImage: "stop.circle.fill")
                }
                .tint(MacTheme.danger)
                .buttonStyle(.borderedProminent)
            } else if current != nil || archive != nil {
                Button("New Capture…") { showOptions = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ready)
            }
        }
    }

    @ViewBuilder
    private func sessionActions(_ session: CaptureSession) -> some View {
        let isSaved = archive != nil
        if !isSaved {
            let archived = saved.contains { $0.id == session.id }
            Button(archived ? "Saved" : "Save") {
                perform {
                    try await api.saveCapture(session.id)
                    saved = try await api.savedCaptures()
                }
            }
            .help("Keep on this Mac. The five most recent saves are retained.")
            .disabled(archived)
        }
        Button("Export…") { export(session, saved: isSaved) }
            .disabled(session.entries.isEmpty)
        Button(isSaved ? "Delete…" : "Clear…", role: .destructive) {
            pendingDelete = CaptureLocation(id: session.id, saved: isSaved)
        }
    }

    private func filters(_ options: CaptureOptions) -> String {
        let host = options.host.isEmpty ? "Any" : options.host
        return "Host: \(host)\nURL: \(options.keyword.isEmpty ? "Any" : options.keyword)"
    }

    private func timestamp(_ milliseconds: Int64) -> String {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000).formatted(date: .abbreviated, time: .standard)
    }

    private func status(_ session: CaptureSession) -> String {
        switch session.stopped {
        case nil: "Recording"
        case "time": "Time limit"
        case "bytes": "Size limit"
        case "count": "Request limit"
        default: "Stopped"
        }
    }

    private func export(_ session: CaptureSession, saved: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "capture-\(session.startedMs).ndjson"
        panel.allowedContentTypes = [UTType(filenameExtension: "ndjson") ?? .data]
        panel.message = "URLs, headers and bodies may contain private data."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        perform { try await api.exportCapture(session, saved: saved, to: url) }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        revision += 1
        operation = Task {
            defer { operation = nil }
            do {
                try await action()
            } catch {
                if !Task.isCancelled {
                    errorMessage = captureError(error)
                }
            }
        }
    }

    /// A delayed poll must not resurrect the previous session after a mutation.
    private func observe() async {
        var nextArchiveRefresh = Date.distantPast
        while !Task.isCancelled {
            if operation == nil {
                let version = revision
                do {
                    let latest = try await api.currentCapture()
                    guard !Task.isCancelled else { return }
                    if version == revision {
                        current = latest
                        ready = true
                        refreshError = nil
                    }
                    if Date.now >= nextArchiveRefresh {
                        let list = try await api.savedCaptures()
                        if version == revision {
                            saved = list
                            if let archive, !list.contains(where: { $0.id == archive.id }) {
                                self.archive = nil
                            }
                            nextArchiveRefresh = .now.addingTimeInterval(10)
                        }
                    }
                } catch {
                    if !Task.isCancelled, version == revision {
                        refreshError = captureError(error)
                    }
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
    }
}

func captureError(_ error: Error) -> String {
    switch error {
    case MeowAPIError.http(status: 404):
        "Capture unavailable. Check that the session still exists and the updated tunnel is running."
    case MeowAPIError.http(status: 401), MeowAPIError.http(status: 403):
        "The tunnel rejected the capture request. Reconnect to refresh its credentials."
    case let MeowAPIError.http(status):
        "The capture request failed (HTTP \(status))."
    default:
        error.localizedDescription
    }
}

private struct CaptureOptionsSheet: View {
    @State private var options: CaptureOptions
    @State private var duration: String
    @State private var requestLimit: String
    let replacesCurrent: Bool
    let start: (CaptureOptions) -> Void
    @Environment(\.dismiss) private var dismiss

    init(current: CaptureOptions?, start: @escaping (CaptureOptions) -> Void) {
        let defaults = current ?? CaptureOptions()
        _options = State(initialValue: defaults)
        _duration = State(initialValue: String(defaults.seconds))
        _requestLimit = State(initialValue: String(defaults.limit))
        replacesCurrent = current != nil
        self.start = start
    }

    private var input: CaptureOptions {
        var result = options
        result.seconds = Int(duration) ?? 0
        result.limit = Int(requestLimit) ?? 0
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New HTTP Capture").font(.title3.weight(.semibold))
            Form {
                TextField("Exact host", text: $options.host, prompt: Text("Any host"))
                TextField("URL contains", text: $options.keyword, prompt: Text("Any URL"))
                TextField("Seconds (1–3600)", text: $duration)
                TextField("Requests (1–500)", text: $requestLimit)
                Picker("Session budget", selection: $options.maxBytes) {
                    sizes([1024, 4096, 8192, 16384, 32768], including: options.maxBytes)
                }
                Picker("Preview per stage", selection: $options.bodyBytes) {
                    Text("Headers only").tag(0)
                    sizes([4, 16, 64, 256, 1024], including: options.bodyBytes)
                }
            }
            .formStyle(.columns)
            Text("URLs and body previews can contain private data. Save a stopped capture to keep it on this Mac.")
                .foregroundStyle(.secondary)
            if replacesCurrent {
                Text("Starting replaces the current capture.").foregroundStyle(MacTheme.warning)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Start Recording") {
                    start(input)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!input.isValid)
            }
        }
        .padding(20)
        .frame(width: 450)
    }

    private func sizes(_ kibibytes: [Int], including selected: Int) -> some View {
        let presets = kibibytes.map { $0 * 1024 }
        let custom = selected > 0 && !presets.contains(selected) ? [selected] : []
        return ForEach(presets + custom, id: \.self) { bytes in
            Text(MacFormat.bytes(Int64(bytes))).tag(bytes)
        }
    }
}
