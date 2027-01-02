import SwiftUI

/// What gets previews: the shoots of a year, grouped by the folder they are in.
struct YearPreviewsSheet: View {
    let model: AppModel
    let year: YearModel

    private struct Shoot: Identifiable {
        var id: String { shoot.path }
        let shoot: YearShoot
        var isOn: Bool
    }

    @State private var groups: [(path: String, shoots: [Shoot])]?
    @State private var lightroom: LightroomPreviews?
    @State private var open: Set<String> = []
    @State private var free: Int64 = 0

    private var chosen: [YearPhoto] { (groups ?? []).flatMap(\.shoots).filter(\.isOn).flatMap(\.shoot.todo) }

    var body: some View {
        let photos = chosen
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Previews of \(year.year)").font(.system(size: 15, weight: .semibold))
                Text("With its own small previews, RAW Viewer shows the year without Lightroom’s previews and without the drives.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            list
            HStack(spacing: 10) {
                if groups != nil {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(photos.count.formatted()) photos, about \(Self.size(needed(photos)))")
                        Text("\(Self.size(free)) free on this Mac")
                            .foregroundStyle(fits(photos) ? AnyShapeStyle(.secondary) : AnyShapeStyle(Theme.rejectRed))
                    }
                    .font(.system(size: 12).monospacedDigit())
                }
                Spacer()
                Button("Cancel") { year.choosesPreviews = false }.keyboardShortcut(.cancelAction)
                Button("Create Previews") { create(photos) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(photos.isEmpty || !fits(photos) || lightroom == nil)
            }
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .task { await plan() }
    }

    @ViewBuilder
    private var list: some View {
        if let groups {
            if groups.isEmpty {
                Text("All previews are up to date").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(groups.indices, id: \.self) { index in
                        DisclosureGroup(isExpanded: isOpen(groups[index].path)) {
                            ForEach(groups[index].shoots) { shoot in
                                row(shoot.shoot.name, [shoot.shoot], isOn: isOn([shoot.id], in: index, group: nil))
                            }
                        } label: {
                            row(groups[index].path, groups[index].shoots.map(\.shoot),
                                isOn: isOn(groups[index].shoots.map(\.id), in: index, group: groups[index].path))
                        }
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func row(_ title: String, _ shoots: [YearShoot], isOn: Binding<Bool>) -> some View {
        let todo = shoots.reduce(0) { $0 + $1.todo.count }, offline = shoots.reduce(0) { $0 + $1.offline }
        return HStack(spacing: 8) {
            Toggle("", isOn: isOn).labelsHidden().disabled(todo == 0)
            Text(title).lineLimit(1).truncationMode(.middle).help(title)
            Spacer()
            if offline > 0 {
                Text("\(offline.formatted()) need \(Self.driveName(shoots))").foregroundStyle(.orange)
                    .help("Connect the drive and open this window again")
            }
            if todo > 0 { Text(todo.formatted()).foregroundStyle(.secondary).monospacedDigit() }
        }
        .font(.system(size: 12))
    }

    private static func driveName(_ shoots: [YearShoot]) -> String {
        let drive = YearBuilder.drive(shoots.first { $0.offline > 0 }?.path ?? "")
        return drive == "/" ? "this Mac" : String(drive.dropFirst("/Volumes/".count))
    }

    private func isOpen(_ path: String) -> Binding<Bool> {
        Binding { open.contains(path) } set: { if $0 { open.insert(path) } else { open.remove(path) } }
    }

    /// A group is on while any of its shoots is, so one click takes all of it out.
    private func isOn(_ ids: [String], in index: Int, group: String?) -> Binding<Bool> {
        Binding {
            groups?[index].shoots.contains { ids.contains($0.id) && $0.isOn } ?? false
        } set: { on in
            guard groups != nil else { return }
            for item in groups![index].shoots.indices where ids.contains(groups![index].shoots[item].id) { groups![index].shoots[item].isOn = on }
            YearBuilder.choose(on, shoots: ids, group: group)
            year.countMissing()
        }
    }

    private func needed(_ photos: [YearPhoto]) -> Int64 { Int64(photos.count * YearBuilder.bytesPerPhoto) }
    /// Leaves 2 GB: a full startup disk is worse than missing previews.
    private func fits(_ photos: [YearPhoto]) -> Bool { needed(photos) + 2_000_000_000 < free }
    private static func size(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

    private func plan() async {
        guard let catalog = year.catalog else { return }
        let photos = year.photos + year.missing, previews = YearPreviews(year: year.year)
        let (shoots, lightroom) = await Task.detached(priority: .userInitiated) {
            let lightroom = LightroomPreviews(catalog: catalog)
            return (YearBuilder.plan(photos, stored: previews.entries(), lightroom: lightroom.entries), lightroom)
        }.value
        let support = AppPaths.applicationSupportDirectory
        free = (try? support.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        let choices = YearBuilder.choices()
        self.lightroom = lightroom
        groups = Dictionary(grouping: shoots, by: \.group).sorted { $0.key < $1.key }.map { group, shoots in
            (group, shoots.map { Shoot(shoot: $0, isOn: !$0.todo.isEmpty && YearBuilder.isChosen(shoot: $0.path, group: group, choices: choices)) })
        }
    }

    private func create(_ photos: [YearPhoto]) {
        guard let lightroom else { return }
        year.choosesPreviews = false
        model.createPreviews(of: year.year, photos: photos, lightroom: lightroom)
    }
}
