import Foundation
import MeowModels
import Observation

/// Keeps the last minute of rate samples even when the Traffic page is closed.
@MainActor
@Observable
final class MacTrafficChartStore {
    private(set) var samples: [TrafficRateSample] = []
    private let window: TimeInterval = 60

    func ingest(_ snapshot: TrafficSnapshot) {
        // A mirrored snapshot can be read again. Keep chart IDs unique.
        guard samples.last?.timestamp != snapshot.timestamp else { return }
        samples.append(TrafficRateSample(
            timestamp: snapshot.timestamp,
            uploadRate: snapshot.uploadRate,
            downloadRate: snapshot.downloadRate,
        ))
        let cutoff = Date().addingTimeInterval(-window)
        samples.removeAll { $0.timestamp < cutoff }
    }
}

struct TrafficRateSample: Identifiable {
    var id: Date {
        timestamp
    }

    let timestamp: Date
    let uploadRate: Int64
    let downloadRate: Int64
}
