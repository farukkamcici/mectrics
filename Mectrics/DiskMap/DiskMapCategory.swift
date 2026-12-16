import MetricsKit
import SwiftUI

extension DiskCategory {
    var title: String {
        switch self {
        case .apps: String(localized: "diskMap.apps", defaultValue: "Apps")
        case .developer: String(localized: "diskMap.developer", defaultValue: "Developer")
        case .code: String(localized: "diskMap.code", defaultValue: "Code folders")
        case .caches: String(localized: "diskMap.caches", defaultValue: "Caches")
        case .containers: String(localized: "diskMap.containers", defaultValue: "Containers & app data")
        case .mail: String(localized: "diskMap.mail", defaultValue: "Mail & Messages")
        case .media: String(localized: "diskMap.media", defaultValue: "Media & documents")
        case .systemData: String(localized: "diskMap.systemData", defaultValue: "System Data")
        case .macOS: String(localized: "diskMap.macOS", defaultValue: "macOS")
        case .swap: String(localized: "mem.swap", defaultValue: "Swap")
        case .snapshots: String(localized: "diskMap.snapshots", defaultValue: "Snapshots & purgeable")
        case .unaccounted: String(localized: "diskMap.unaccounted", defaultValue: "Unaccounted")
        case .free: String(localized: "disk.free", defaultValue: "Free")
        @unknown default: "—"
        }
    }

    var color: Color {
        switch self {
        case .apps: .blue
        case .developer: .indigo
        case .code: .purple
        case .caches: .orange
        case .containers: .teal
        case .mail: .cyan
        case .media: .pink
        case .systemData: .mint
        case .macOS: .gray
        case .swap: .brown
        case .snapshots: .yellow
        case .unaccounted: .secondary
        case .free: .primary.opacity(0.12)
        @unknown default: .secondary
        }
    }
}
