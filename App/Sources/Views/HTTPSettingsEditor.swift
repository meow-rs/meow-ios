import SwiftUI

struct HTTPSettingsEditor: View {
    enum Page { case mitm, modules }

    let page: Page
    @Binding var settings: HTTPSettings
    @Environment(VpnManager.self) private var vpn
    @Environment(\.dismiss) private var dismiss
    @State private var draft: HTTPSettings
    @State private var hostList: String
    @State private var source = ""
    @State private var certificate: URL?
    @State private var busy = false
    @State private var failed = false

    init(page: Page, settings: Binding<HTTPSettings>) {
        self.page = page
        _settings = settings
        _draft = State(initialValue: settings.wrappedValue)
        _hostList = State(initialValue: settings.wrappedValue.hosts.joined(separator: "\n"))
    }

    private var pendingModule: HTTPSettings.Module? {
        guard let module = HTTPSettings.Module(source),
              !draft.modules.contains(where: { $0.id == module.id }) else { return nil }
        return module
    }

    private var hasSource: Bool {
        !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var invalidHosts: Bool {
        draft.mitm && !draft.hosts.allSatisfy(HTTPSettings.isHost)
    }

    private var canSave: Bool {
        switch vpn.stage {
        case .preparing, .connecting, .stopping: return false
        default: break
        }
        switch page {
        case .mitm:
            return !draft.mitm || (!invalidHosts && certificate != nil &&
                (!draft.hosts.isEmpty || draft.modules.contains(where: \.enabled)))
        case .modules:
            return !hasSource || pendingModule != nil
        }
    }

    var body: some View {
        Form {
            switch page {
            case .mitm: mitm
            case .modules: modules
            }
        }
        .disabled(busy)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(page == .mitm ? "MITM" : "http.modules")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(busy)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if busy {
                    ProgressView()
                } else {
                    Button("http.save", action: save)
                        .disabled(!canSave || (draft == settings && pendingModule == nil))
                        .accessibilityIdentifier("http.save")
                }
            }
        }
        .alert("common.error", isPresented: $failed) {
            Button("common.ok", role: .cancel) {}
        } message: {
            Text("http.settings.error")
        }
    }

    @ViewBuilder private var mitm: some View {
        Section {
            Toggle("MITM", isOn: $draft.mitm)
                .accessibilityIdentifier("http.enable")
        } footer: {
            Text("http.mitm.hint")
        }
        if draft.mitm {
            Section {
                TextField("http.hosts", text: $hostList, axis: .vertical)
                    .lineLimit(2 ... 8)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("http.hosts")
                    .onChange(of: hostList) {
                        draft.hosts = hostList.split { $0.isWhitespace || $0 == "," }.map { $0.lowercased() }
                    }
            } footer: {
                if invalidHosts { Text("http.hosts.error").foregroundStyle(.red) }
            }

            Section {
                if let certificate {
                    ShareLink(item: certificate) {
                        Label("http.export", systemImage: "square.and.arrow.up")
                    }
                    .accessibilityIdentifier("http.export")
                } else {
                    Button("http.generate", systemImage: "key", action: generate)
                        .accessibilityIdentifier("http.generate")
                }
            } footer: {
                Text("http.trust")
            }
            .onAppear {
                let identity = HTTPSettings.directory.appending(path: "identity.json")
                if certificate == nil, FileManager.default.fileExists(atPath: identity.path) {
                    generate()
                }
            }
        }
    }

    @ViewBuilder private var modules: some View {
        Section {
            HStack {
                TextField("http.url", text: $source)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit(addModule)
                    .accessibilityIdentifier("http.url")
                Button(action: addModule) {
                    Label("subscriptions.add.button.add", systemImage: "plus.circle.fill")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(pendingModule == nil)
                .accessibilityIdentifier("http.add")
            }
        } footer: {
            if hasSource, pendingModule == nil {
                Text("http.url.error").foregroundStyle(.red)
            } else {
                Text("http.modules.hint")
            }
        }
        if !draft.modules.isEmpty {
            Section {
                ForEach($draft.modules) { $module in
                    Toggle(isOn: $module.enabled) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(module.label).lineLimit(1)
                            Text(URL(string: module.url)?.host ?? "")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .onDelete { draft.modules.remove(atOffsets: $0) }
                .onMove { draft.modules.move(fromOffsets: $0, toOffset: $1) }
            }
        }
    }

    private func addModule() {
        guard let pendingModule else { return }
        draft.modules.append(pendingModule)
        source = ""
    }

    private func generate() {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                certificate = try await HTTPSettings.certificate()
            } catch {
                failed = true
            }
        }
    }

    private func save() {
        guard !busy else { return }
        var candidate = draft
        if let pendingModule { candidate.modules.append(pendingModule) }
        if candidate.hosts.isEmpty, !candidate.modules.contains(where: \.enabled) {
            candidate.mitm = false
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await candidate.save(connected: vpn.stage == .connected)
                settings = candidate
                dismiss()
            } catch {
                failed = true
            }
        }
    }
}
