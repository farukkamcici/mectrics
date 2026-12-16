import AppKit
import MetricsKit
import SwiftUI

struct DiskMapView: View {
    static var title: String { String(localized: "diskMap.title", defaultValue: "Disk map") }

    let store: DiskMapStore
    @State private var byGrowth = false
    @State private var descending = true
    @State private var expanded: Set<DiskCategory> = []

    var body: some View {
        VStack(spacing: ExperienceSpacing.medium) {
            header
            if store.failed {
                Text(String(localized: "diskMap.error", defaultValue: "Couldn’t refresh the disk map. Try scanning again."))
            }
            if store.saveFailed {
                Text(String(localized: "diskMap.saveError", defaultValue: "Couldn’t save scan history."))
            }
            if let report = store.report {
                VStack(alignment: .leading, spacing: ExperienceSpacing.xSmall) {
                    capacityBar(report)
                    Text(String(localized: "diskMap.purgeableNote",
                                defaultValue: "About \(size(report.purgeableBytes)) of used space is purgeable."))
                        .font(ExperienceTypography.supporting)
                        .foregroundStyle(.secondary)
                }
                if report.excessAllocatedBytes > 0 {
                    Label {
                        Text(String(localized: "diskMap.excess",
                                    defaultValue: "Allocated sizes exceed Data usage by \(size(report.excessAllocatedBytes)). Category totals are scaled to fit."))
                    } icon: { Image(systemName: "square.on.square") }
                    .font(.callout)
                }
                columns
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(sorted(report)) { row in
                            category(row, report: report)
                            Divider()
                        }
                    }
                }
            } else {
                Spacer()
                if store.busy {
                    Label(String(localized: "diskMap.scanning", defaultValue: "Scanning folders…"),
                          systemImage: "folder")
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let live = store.live { memory(live) }
        }
        .padding(ExperienceSpacing.xLarge)
        .monospacedDigit()
    }

    private var header: some View {
        HStack(spacing: ExperienceSpacing.medium) {
            Image(systemName: "internaldrive.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: ExperienceSpacing.xSmall) {
                if let disk = store.live?.container {
                    Text(verbatim: "\(size(disk.capacityBytes)) · APFS \(disk.id)")
                        .font(ExperienceTypography.metricValue)
                } else {
                    Text(Self.title).font(ExperienceTypography.metricValue)
                }
                if let date = store.report?.scannedAt {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let relative = RelativeDateTimeFormatter()
                        let age = relative.localizedString(for: date, relativeTo: context.date)
                        Text(String(localized: "diskMap.age", defaultValue: "Scanned \(age)"))
                            .font(ExperienceTypography.supporting)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer()
            rootsMenu
            if store.busy {
                ProgressView().controlSize(.small)
                Button(String(localized: "diskMap.cancel", defaultValue: "Cancel")) { store.cancel() }
            } else {
                Button {
                    store.refresh(force: true)
                } label: {
                    Label(String(localized: "diskMap.rescan", defaultValue: "Rescan"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private var rootsMenu: some View {
        Menu {
            ForEach(store.roots, id: \.self) { root in
                Button {
                    store.changeRoots(store.roots.filter { $0 != root })
                } label: {
                    Label(root, systemImage: "minus.circle")
                }
            }
            Divider()
            Button(String(localized: "diskMap.add", defaultValue: "Add code folders…")) {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.allowsMultipleSelection = true
                panel.begin { result in
                    guard result == .OK else { return }
                    store.changeRoots(Set(store.roots + panel.urls.map(\.path)).sorted())
                }
            }
            Button(String(localized: "diskMap.reset", defaultValue: "Restore default folders")) {
                store.changeRoots(DiskMap.defaultRoots)
            }
        } label: {
            Label(DiskCategory.code.title, systemImage: "folder.badge.gearshape")
        }
        .fixedSize()
        .disabled(store.busy)
    }

    private func capacityBar(_ report: DiskMapReport) -> some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(report.categories) { row in
                    Rectangle()
                        .fill(row.id.color)
                        .frame(width: geometry.size.width * CGFloat(row.bytes) / CGFloat(report.container.capacityBytes))
                        .help("\(row.id.title(snapshotCount: report.snapshotCount)) · \(size(row.bytes))")
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: ExperienceRadius.compact))
        }
        .frame(height: 24)
        .accessibilityHidden(true)
    }

    private var columns: some View {
        HStack(spacing: ExperienceSpacing.medium) {
            Text(String(localized: "diskMap.category", defaultValue: "Category"))
            Spacer()
            sortButton(String(localized: "diskMap.size", defaultValue: "Size"), growth: false)
            Text(String(localized: "diskMap.share", defaultValue: "Share"))
                .frame(width: 76, alignment: .trailing)
            sortButton(String(localized: "diskMap.growth", defaultValue: "7-day change"), growth: true)
        }
        .font(ExperienceTypography.status)
        .foregroundStyle(.secondary)
        .padding(.horizontal, ExperienceSpacing.small)
    }

    private func sortButton(_ text: String, growth: Bool) -> some View {
        Button {
            descending = byGrowth == growth ? !descending : true
            byGrowth = growth
        } label: {
            HStack(spacing: ExperienceSpacing.xSmall) {
                if byGrowth == growth { Image(systemName: descending ? "arrow.down" : "arrow.up") }
                Text(text)
            }
            .frame(width: 134, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func change(_ row: DiskCategoryTotal) -> Int64? {
        store.baseline[row.id.rawValue].map { row.bytes - $0 }
    }

    private func sorted(_ report: DiskMapReport) -> [DiskCategoryTotal] {
        report.categories.sorted { left, right in
            let a = byGrowth ? change(left) : left.bytes
            let b = byGrowth ? change(right) : right.bytes
            guard let a, let b else { return a != nil }
            return descending ? a > b : a < b
        }
    }

    private func category(_ row: DiskCategoryTotal, report: DiskMapReport) -> some View {
        let open = expanded.contains(row.id)
        let capacity = report.container.capacityBytes
        let gaps = row.id == .unaccounted && report.unreadable.count > 0 ? report.unreadable : nil
        let canExpand = !row.topFolders.isEmpty || gaps?.paths.isEmpty == false
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                if open { expanded.remove(row.id) } else { expanded.insert(row.id) }
            } label: {
                HStack(spacing: ExperienceSpacing.medium) {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(width: 10).opacity(canExpand ? 1 : 0)
                    Circle().fill(row.id.color).frame(width: 10, height: 10)
                    Text(row.id.title(snapshotCount: report.snapshotCount)).fontWeight(.medium)
                    Spacer(minLength: 0)
                    Text(size(row.bytes)).frame(width: 134, alignment: .trailing)
                    Text((Double(row.bytes) / Double(capacity)).formatted(.percent.precision(.fractionLength(1))))
                        .foregroundStyle(.secondary).frame(width: 76, alignment: .trailing)
                    let delta = change(row)
                    Text(delta.map { ($0 > 0 ? "+" : "") + size($0) } ?? "—")
                        .foregroundStyle((delta ?? 0) > 0 ? Color.orange : Color.secondary)
                        .frame(width: 134, alignment: .trailing)
                }
                .padding(ExperienceSpacing.small)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .allowsHitTesting(canExpand)
            .accessibilityRemoveTraits(canExpand ? [] : .isButton)
            if let gaps {
                access(gaps)
            }
            if open {
                ForEach(row.topFolders, id: \.path) { folder in
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path)])
                    } label: {
                        HStack {
                            Image(systemName: "folder")
                            Text(verbatim: folder.path).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            Text(size(folder.bytes))
                            Image(systemName: "arrow.up.forward")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "diskMap.reveal", defaultValue: "Reveal in Finder"))
                    .padding(.vertical, ExperienceSpacing.xSmall)
                    .padding(.horizontal, ExperienceSpacing.large)
                }
                ForEach(gaps?.paths ?? [], id: \.self) { path in
                    Text(verbatim: path).font(.caption).textSelection(.enabled).padding(.leading)
                }
            }
        }
        .padding(.bottom, open ? ExperienceSpacing.small : 0)
        .background(open ? Color.primary.opacity(ExperienceSurface.subtleFillOpacity) : .clear,
                    in: RoundedRectangle(cornerRadius: ExperienceRadius.standard))
    }

    private func access(_ gaps: DiskAccessGaps) -> some View {
        HStack {
            Label(String(localized: "diskMap.denied", defaultValue: "Not readable: \(gaps.count)"),
                  systemImage: "lock")
            Text(String(localized: "diskMap.reason", defaultValue: "May require Full Disk Access or admin rights."))
            Spacer()
            Button(String(localized: "diskMap.access", defaultValue: "Full Disk Access")) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    NSWorkspace.shared.open(url)
                }
            }
            .controlSize(.small)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, ExperienceSpacing.small)
        .padding(.bottom, ExperienceSpacing.small)
    }

    private func memory(_ live: DiskVolumeReading) -> some View {
        HStack(spacing: ExperienceSpacing.small) {
            Label(String(localized: "mem.swap", defaultValue: "Swap"), systemImage: "arrow.left.arrow.right")
            if let used = live.swap.usedBytes, let total = live.swap.totalBytes {
                Text(verbatim: "\(size(used)) / \(size(total))").fontWeight(.medium)
            } else {
                Text(verbatim: "—")
            }
            Spacer()
            Label(String(localized: "mem.pressure", defaultValue: "Pressure"), systemImage: "memorychip")
            Text(live.pressure?.localizedName ?? "—").fontWeight(.medium)
        }
        .font(ExperienceTypography.supporting)
        .padding(ExperienceSpacing.medium)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: ExperienceRadius.standard))
    }

    private func size(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .decimal, spellsOutZero: false))
    }
}
