import MeowModels
import SwiftData
import SwiftUI

/// Route-mode picker plus the engine's auxiliary screens. The owner holds
/// `routeMode` and `auxiliaryDestination` and attaches the
/// `navigationDestination`: this section moves between a `List` row (compact
/// width) and its own column (regular width) as the device folds, and state
/// kept here would reset on every move — popping a pushed screen mid-fold.
struct EngineOverviewSection: View {
    let showsStatusSummary: Bool
    let settings: HTTPSettings
    let settingsFailed: Bool
    @Binding var routeMode: RouteMode
    @Binding var auxiliaryDestination: EngineAuxiliaryDestination?

    @Environment(AppModel.self) private var appModel
    @Environment(VpnManager.self) private var vpnManager
    @Environment(AppIPCBridge.self) private var ipcBridge
    @Environment(MeowAPI.self) private var meowAPI
    @Environment(\.scenePhase) private var scenePhase
    @Query(filter: #Predicate<Profile> { $0.isSelected }) private var selected: [Profile]

    init(
        showsStatusSummary: Bool = true,
        settings: HTTPSettings,
        settingsFailed: Bool,
        routeMode: Binding<RouteMode>,
        auxiliaryDestination: Binding<EngineAuxiliaryDestination?>,
    ) {
        self.showsStatusSummary = showsStatusSummary
        self.settings = settings
        self.settingsFailed = settingsFailed
        _routeMode = routeMode
        _auxiliaryDestination = auxiliaryDestination
    }

    var body: some View {
        VStack(spacing: 16) {
            if showsStatusSummary {
                primaryCard
                trafficRow
            }
            routeModeRow
            HTTPToolsSection(settings: settings, failed: settingsFailed, destination: $auxiliaryDestination)
            auxiliaryNavSection
        }
        .task(id: vpnManager.stage) {
            await refreshRouteMode()
        }
        .task(id: appModel.replayGeneration) {
            await refreshRouteMode()
        }
        .refreshable {
            await refreshRouteMode()
        }
        // The route-mode widget can switch modes while the app is in the
        // background; re-sync the picker when the user comes back.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await refreshRouteMode() }
        }
    }

    // MARK: - Primary card

    private var primaryCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .center, spacing: 14) {
                    VpnStatusGlyph(stage: vpnManager.stage)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(stageBadgeText)
                            .font(.title2.weight(.semibold))
                            .accessibilityIdentifier("home.badge.state")
                        Text(profileName)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .accessibilityIdentifier("home.profile.name")
                    }
                    Spacer()
                }

                HStack(spacing: 18) {
                    PacketStat(
                        systemImage: "arrow.down.to.line.square",
                        count: ipcBridge.currentTraffic.ingressPackets,
                        label: "home.packet.ingress",
                    )
                    PacketStat(
                        systemImage: "arrow.up.to.line.square",
                        count: ipcBridge.currentTraffic.egressPackets,
                        label: "home.packet.egress",
                    )
                    Spacer()
                }
            }
        }
    }

    // MARK: - Traffic row

    private var trafficRow: some View {
        HStack(spacing: 12) {
            TrafficTile(
                title: "home.traffic.upload",
                bytes: ipcBridge.currentTraffic.uploadBytes,
                rate: ipcBridge.currentTraffic.uploadRate,
                systemImage: "arrow.up",
            )
            TrafficTile(
                title: "home.traffic.download",
                bytes: ipcBridge.currentTraffic.downloadBytes,
                rate: ipcBridge.currentTraffic.downloadRate,
                systemImage: "arrow.down",
            )
        }
    }

    // MARK: - Route mode

    /// Custom binding so the picker's set-path issues the PATCH and the
    /// get-path stays in sync with the @State value. Setting `routeMode`
    /// directly via `.onChange` re-triggered the PATCH whenever
    /// `refreshRouteMode()` synced from the server.
    private var routeModeBinding: Binding<RouteMode> {
        Binding(
            get: { routeMode },
            set: { new in
                guard new != routeMode else { return }
                routeMode = new
                Task { await applyRouteMode(new) }
            },
        )
    }

    private var routeModeRow: some View {
        GlassCard {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.swap")
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text("home.routeMode.title")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Picker("home.routeMode.title", selection: routeModeBinding) {
                    ForEach(RouteMode.allCases) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!isConnected)
                .frame(maxWidth: 220)
                .accessibilityIdentifier("home.routeMode.picker")
            }
        }
    }

    // MARK: - Auxiliary nav

    private var auxiliaryNavSection: some View {
        GlassCard {
            VStack(spacing: 0) {
                NavRow(
                    title: "home.nav.rules",
                    systemImage: "arrow.triangle.branch",
                    identifier: "home.nav.rules",
                ) { auxiliaryDestination = .rules }

                Divider().padding(.leading, 42)

                NavRow(
                    title: "home.nav.providers",
                    systemImage: "tray.full",
                    identifier: "home.nav.providers",
                ) { auxiliaryDestination = .providers }

                Divider().padding(.leading, 42)

                NavRow(
                    title: "home.nav.diagnostics",
                    systemImage: "stethoscope",
                    identifier: "home.nav.diagnostics",
                ) { auxiliaryDestination = .diagnostics }
            }
        }
    }

    // MARK: - Derived state

    private var profileName: String {
        selected.first?.name ?? String(
            localized: "home.profile.none",
            comment: "Placeholder shown in profile-name slot when no subscription profile is selected",
        )
    }

    private var isConnected: Bool {
        vpnManager.stage == .connected
    }

    private var stageBadgeText: LocalizedStringKey {
        switch vpnManager.stage {
        case .idle, .stopped, .error: "home.badge.disconnected"
        case .preparing: "home.badge.preparing"
        case .connecting: "home.badge.connecting"
        case .connected: "home.badge.connected"
        case .stopping: "home.badge.disconnecting"
        }
    }
}

// MARK: - Actions

// Methods split into an extension so swiftlint's `type_body_length` counts
// only the declarative surface (stored state + subviews) — the action layer
// is wiring between the view and the engine and reads as a separate concern.

private extension EngineOverviewSection {
    func refreshRouteMode() async {
        guard vpnManager.stage == .connected else { return }
        do {
            let resp = try await meowAPI.getConfigs()
            if let mode = RouteMode(wire: resp.mode) {
                routeMode = mode
                WidgetReloader.routeModeDidChange(mode)
            }
        } catch {
            // Leave the picker at its last known value — re-syncs on next refresh.
        }
    }

    func applyRouteMode(_ mode: RouteMode) async {
        guard vpnManager.stage == .connected else { return }
        do {
            try await meowAPI.setMode(mode.wire)
            WidgetReloader.routeModeDidChange(mode)
        } catch {
            // Re-fetch to revert the segmented control if the engine rejected it.
            await refreshRouteMode()
        }
    }
}

// MARK: - Route mode

extension RouteMode {
    var label: LocalizedStringKey {
        switch self {
        case .rule: "home.routeMode.rule"
        case .all: "home.routeMode.all"
        case .direct: "home.routeMode.direct"
        }
    }
}

enum EngineAuxiliaryDestination: Identifiable {
    case capture, mitm, modules
    case rules
    case providers
    case diagnostics

    var id: Self {
        self
    }
}

/// The pushed screen for an `EngineAuxiliaryDestination`. Attach via
/// `.navigationDestination(item:)` on a stable ancestor, never inside a lazy
/// container.
struct EngineAuxiliaryDestinationView: View {
    let destination: EngineAuxiliaryDestination
    @Binding var settings: HTTPSettings

    var body: some View {
        switch destination {
        case .capture:
            HTTPCaptureView()
        case .mitm:
            HTTPSettingsEditor(page: .mitm, settings: $settings)
        case .modules:
            HTTPSettingsEditor(page: .modules, settings: $settings)
        case .rules:
            RulesView()
        case .providers:
            ProvidersView()
        case .diagnostics:
            DiagnosticsPanelView()
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("home.nav.diagnostics")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - Subviews

private struct PacketStat: View {
    let systemImage: String
    let count: Int64
    let label: LocalizedStringKey

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(count)")
                    .font(.footnote.monospacedDigit().weight(.semibold))
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text("\(count)"))
        .accessibilityAddTraits(.updatesFrequently)
    }
}

private struct TrafficTile: View {
    let title: LocalizedStringKey
    let bytes: Int64
    let rate: Int64
    let systemImage: String

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 6) {
                Label(title, systemImage: systemImage)
                    .font(.caption.smallCaps())
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: rate, countStyle: .binary) + "/s")
                    .font(.title3.bold())
                    .monospacedDigit()
                Text(
                    "home.traffic.total \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary))",
                    comment: "Total bytes label under the rate display; %@ = formatted byte count",
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.updatesFrequently)
    }
}
