import SwiftUI

struct HTTPToolsSection: View {
    let settings: HTTPSettings
    let failed: Bool
    @Binding var destination: EngineAuxiliaryDestination?
    @Environment(RequestHistory.self) private var history

    var body: some View {
        GlassCard {
            VStack(spacing: 0) {
                NavRow(
                    title: "http.capture",
                    systemImage: "record.circle",
                    identifier: "home.nav.capture",
                    value: String(localized: history.running ? "widget.control.on" : "widget.control.off"),
                ) { destination = .capture }

                Divider().padding(.leading, 42)

                NavRow(
                    title: "MITM",
                    systemImage: "lock.shield",
                    identifier: "home.nav.mitm",
                    value: String(localized: settings.mitm ? "widget.control.on" : "widget.control.off"),
                ) { destination = .mitm }
                    .disabled(failed)

                Divider().padding(.leading, 42)

                NavRow(
                    title: "http.modules",
                    systemImage: "puzzlepiece.extension",
                    identifier: "home.nav.modules",
                    value: settings.modules.filter(\.enabled).count.formatted(),
                ) { destination = .modules }
                    .disabled(failed)
                if failed {
                    Text("http.settings.error").font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .observeCapture()
    }
}

/// Recheck on presentation and foregrounding. Only an active session needs
/// periodic updates (including when it reaches its time or size limit).
private struct CaptureUpdates: ViewModifier {
    @Environment(MeowAPI.self) private var api
    @Environment(RequestHistory.self) private var history
    @Environment(VpnManager.self) private var vpn
    @Environment(\.scenePhase) private var scene

    func body(content: Content) -> some View {
        let enabled = vpn.stage == .connected && scene == .active && !history.busy
        content.task(id: enabled) {
            if enabled { await history.pollCapture(api: api) }
        }
    }
}

extension View {
    func observeCapture() -> some View {
        modifier(CaptureUpdates())
    }
}

struct HTTPCaptureView: View {
    @Environment(MeowAPI.self) private var api
    @Environment(VpnManager.self) private var vpn
    @Environment(RequestHistory.self) private var history
    @State private var host = ""
    @State private var commandFailed = false

    private var connected: Bool { vpn.stage == .connected }
    private var filter: String { host.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var invalid: Bool { !filter.isEmpty && (!HTTPSettings.isHost(filter) || filter.contains("*")) }

    var body: some View {
        Form {
            Section {
                if history.running, let capture = history.capture {
                    Button {
                        perform(.stop(capture.id))
                    } label: {
                        HStack {
                            Label("http.stop", systemImage: "stop.circle.fill").foregroundStyle(.red)
                            Spacer()
                            Text(capture.options.host)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    .accessibilityIdentifier("http.stop")
                } else {
                    TextField("http.host", text: $host)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("http.host")
                    Button("http.start", systemImage: "record.circle") { perform(.start(host: filter)) }
                        .disabled(!connected || invalid)
                        .accessibilityIdentifier("http.start")
                }
            } footer: {
                if !connected {
                    Text("statistics.offline")
                } else if history.captureFailed {
                    Text("http.capture.error").foregroundStyle(.red)
                } else if !history.running, invalid {
                    Text("http.host.error").foregroundStyle(.red)
                } else {
                    Text("http.capture.hint")
                }
            }
            if let capture = history.capture {
                Section {
                    LabeledContent("utility.nav.requests", value: capture.entries.count.formatted())
                    if !history.running {
                        Button("http.clear", role: .destructive) { perform(.clear(capture.id)) }
                            .accessibilityIdentifier("http.clear")
                    }
                } footer: {
                    Text("http.capture.location")
                }
            }
        }
        .disabled(history.busy)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("http.capture")
        .navigationBarTitleDisplayMode(.inline)
        .alert("http.capture.error", isPresented: $commandFailed) {
            Button("common.ok", role: .cancel) {}
        }
        .onChange(of: history.capture?.id, initial: true) {
            if let capture = history.capture { host = capture.options.host }
        }
        .observeCapture()
    }

    private func perform(_ command: MeowAPI.CaptureCommand) {
        Task {
            do {
                try await history.perform(command, api: api)
            } catch {
                commandFailed = true
            }
        }
    }
}
