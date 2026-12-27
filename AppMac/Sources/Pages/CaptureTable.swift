import SwiftUI

struct CaptureTable: View {
    let api: MeowAPI
    let session: CaptureSession
    let location: CaptureLocation
    @State private var selection: Int?
    @State private var search = ""

    private var entries: [CaptureSession.Entry] {
        guard !search.isEmpty else { return session.entries }
        return session.entries.filter {
            $0.url.localizedCaseInsensitiveContains(search)
                || $0.method.localizedCaseInsensitiveContains(search)
                || $0.status.map(String.init) == search
        }
    }

    var body: some View {
        VSplitView {
            Table(entries, selection: $selection) {
                TableColumn("Time") { entry in
                    Text(Date(timeIntervalSince1970: Double(entry.timeMs) / 1000), format: MacFormat.clock)
                        .monospacedDigit()
                }
                .width(76)
                TableColumn("Method", value: \.method).width(68)
                TableColumn("Status") { entry in
                    Text(entry.status.map(String.init) ?? "—")
                        .monospacedDigit()
                        .foregroundStyle((entry.status ?? 0) >= 400 ? MacTheme.danger : MacTheme.ink)
                }
                .width(46)
                TableColumn("URL") { entry in
                    Text(entry.url).lineLimit(1).truncationMode(.middle).help(entry.url)
                }
                .width(min: 150, ideal: 240)
                TableColumn("Duration") { entry in
                    if entry.complete {
                        Text("\(entry.elapsedMs) ms").monospacedDigit()
                    } else {
                        Text(session.stopped == nil ? "Pending" : "Partial").foregroundStyle(.secondary)
                    }
                }
                .width(80)
            }
            .frame(minHeight: 120)
            .overlay {
                if entries.isEmpty {
                    ContentUnavailableView(
                        search.isEmpty ? "No Requests" : "No Matches",
                        systemImage: "doc.text.magnifyingglass",
                        description: Text(emptyMessage),
                    )
                }
            }
            .contextMenu(forSelectionType: Int.self) { ids in
                if let entry = entries.first(where: { ids.contains($0.id) }) {
                    Button("Copy URL") { MacPasteboard.copy(entry.url) }
                }
            }
            if let entry = entries.first(where: { $0.id == selection }) {
                CaptureInspector(api: api, location: location, entry: entry, stopped: session.stopped != nil)
                    .id(entry.id)
                    .frame(minHeight: 170, idealHeight: 260)
            }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "URL, method or status")
    }

    private var emptyMessage: String {
        if !search.isEmpty { return "Try a different URL, method or status." }
        if session.stopped != nil { return "The session ended without matching requests." }
        return "Waiting for HTTP through the mixed proxy or HTTPS on a host selected by MITM."
    }
}

private struct CaptureInspector: View {
    let api: MeowAPI
    let location: CaptureLocation
    let entry: CaptureSession.Entry
    let stopped: Bool
    @State private var record: CaptureRecord?
    @State private var events: [CaptureScriptEvent] = []
    @State private var phase = Phase.request
    @State private var failure: String?
    @State private var retry = 0

    private struct LoadKey: Equatable {
        let finished: Bool
        let retry: Int
    }

    private enum Phase: String, CaseIterable {
        case request = "Request"
        case upstream = "Upstream Request"
        case origin = "Origin Response"
        case response = "Response"
    }

    private func message(_ phase: Phase) -> CaptureRecord.Message? {
        switch phase {
        case .request: record?.request
        case .upstream: record?.upstreamRequest
        case .origin: record?.originResponse
        case .response: record?.response
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let failure {
                HStack {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(MacTheme.danger)
                    Button("Retry") { retry += 1 }
                }
            } else if record == nil {
                ProgressView().controlSize(.small)
            }
            if let message = message(phase) {
                Picker("Stage", selection: $phase) {
                    ForEach(Phase.allCases, id: \.self) { stage in
                        if self.message(stage) != nil {
                            Text(stage.rawValue).tag(stage)
                        }
                    }
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(headline).fontWeight(.medium)
                        if let id = entry.requestId {
                            Text("Request ID \(id)").font(.caption.monospaced())
                        }
                        ForEach(events) { event in
                            Text(event.description)
                                .font(.caption)
                        }
                        CaptureMessageView(message: message)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
                .id(phase)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .macCard()
        .padding(.top, 8)
        .task(id: LoadKey(finished: stopped || entry.complete, retry: retry)) { await load() }
    }

    private var headline: String {
        switch phase {
        case .request: "\(entry.method) \(entry.url)"
        case .upstream: "\(entry.method) \(record?.upstreamUrl ?? entry.url)"
        case .origin: "HTTP \(record?.originStatus.map(String.init) ?? "—")"
        case .response: "HTTP \(entry.status.map(String.init) ?? "—")"
        }
    }

    /// Read only the selected exchange. Fetch it once more when the overview
    /// reports completion or a stop freezes a partial body.
    private func load() async {
        repeat {
            do {
                let next = try await api.captureRecord(at: location, index: entry.index)
                try Task.checkCancellation()
                record = next
                failure = nil
                if let id = entry.requestId, entry.complete || stopped {
                    events = await (try? api.captureEvents(for: id)) ?? []
                }
            } catch {
                if !Task.isCancelled {
                    failure = captureError(error)
                }
            }
            if stopped || entry.complete { return }
            try? await Task.sleep(for: .seconds(1))
        } while !Task.isCancelled
    }
}

private struct CaptureMessageView: View {
    let message: CaptureRecord.Message

    var body: some View {
        HStack {
            SectionLabel("Headers")
            if !message.complete {
                Text("Incomplete").foregroundStyle(MacTheme.warning)
            }
            if message.truncated {
                Text("Truncated").foregroundStyle(MacTheme.warning)
            }
        }
        Text(verbatim: message.headerText).font(.callout.monospaced())
        Divider()
        HStack {
            SectionLabel("Body")
            Text("\(message.bodyBase64.count) of \(message.bytes) bytes").foregroundStyle(.secondary)
        }
        if !message.bodyBase64.isEmpty {
            let text = String(data: message.bodyBase64, encoding: .utf8)
            let preview = text ?? message.bodyBase64.base64EncodedString()
            if text == nil {
                Text("Binary · Base64").font(.caption)
            }
            Text(verbatim: String(preview.prefix(16384))).font(.callout.monospaced())
            if preview.utf8.count > 16384 {
                Button("Copy Full Preview") { MacPasteboard.copy(preview) }
            }
        }
    }
}
