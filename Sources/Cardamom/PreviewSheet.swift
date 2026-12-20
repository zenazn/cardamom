import CardamomCore
import SwiftUI

/// Dry run: shows exactly what an import would do, without copying anything.
struct PreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var model: AppModel
    @ObservedObject var card: Card
    @State private var selected: UUID?

    private var plan: DestinationPlan? {
        card.plans.first { $0.dest.id == selected } ?? card.plans.first
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import Preview").font(.title2.bold())
                    Text("What importing \(card.name) would do right now. Nothing is copied until you press Import.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding([.horizontal, .top], 18)
            .padding(.bottom, 12)

            if card.plans.isEmpty {
                Text(card.planning || card.scanning ? "Checking…" : "No enabled destinations.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                if card.plans.count > 1 {
                    Picker("", selection: Binding(get: { plan?.dest.id }, set: { selected = $0 })) {
                        ForEach(card.plans, id: \.dest.id) { p in
                            Text("\(p.dest.name) (\(p.todo.count.formatted()))").tag(UUID?.some(p.dest.id))
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .padding(.horizontal, 18)
                    .padding(.bottom, 10)
                }
                if let plan { PlanPreview(plan: plan).id(plan.dest.id) }
            }

            Divider()
            HStack {
                if card.planning { ProgressView().controlSize(.small) }
                Button("Refresh") { model.replan(card) }.disabled(card.planning || card.importing)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import \(card.todoCount.formatted()) Files") {
                    dismiss()
                    model.startImport(card)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(card.planning || card.importing || card.todoCount == 0)
            }
            .padding(14)
        }
        .frame(width: 760, height: 560)
    }
}

private struct PlanPreview: View {
    let plan: DestinationPlan

    private struct Row: Identifiable {
        let id: String
        let name: String
        let from: String
        let to: String
        let size: Int64
    }

    private var rows: [Row] {
        plan.todo.map { item in
            let to: String
            switch plan.dest.type {
            case .photos:
                to = plan.dest.photosAlbum.isEmpty ? "Photos library" : "Photos library · “\(plan.dest.photosAlbum)”"
            case .folder:
                to = item.relDir.isEmpty ? item.file.name : "\(item.relDir)/\(item.file.name)"
            }
            return Row(id: item.file.relPath, name: item.file.name, from: item.file.relPath, to: to, size: item.file.size)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            summary.padding(.horizontal, 18)
            if plan.todo.isEmpty {
                Text("Nothing to copy to this destination.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Table(rows) {
                    TableColumn("On card") { Text($0.from).font(.callout.monospaced()).lineLimit(1).truncationMode(.head) }
                    TableColumn(plan.dest.type == .photos ? "Goes to" : "Copied to (under \((plan.dest.folderPath as NSString).lastPathComponent))") {
                        Text($0.to).font(.callout.monospaced()).lineLimit(1).truncationMode(.head)
                    }
                    TableColumn("Size") { Text(formatBytes($0.size)).monospacedDigit().foregroundStyle(.secondary) }
                        .width(80)
                }
            }
        }
    }

    @ViewBuilder private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let why = plan.unavailable {
                Label("\(why) — this destination would be skipped.", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange)
            }
            Text(parts.joined(separator: " · ")).foregroundStyle(.secondary)
            if plan.dest.type == .folder, !plan.dest.folderPath.isEmpty {
                Text((plan.dest.folderPath as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced()).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .font(.callout)
    }

    private var parts: [String] {
        var p = ["\(plan.todo.count.formatted()) to copy (\(formatBytes(plan.todoBytes)))"]
        if plan.done > 0 { p.append("\(plan.done.formatted()) imported before") }
        if !plan.foundPresent.isEmpty { p.append("\(plan.foundPresent.count.formatted()) already there, will be skipped") }
        let ignored = plan.matching == 0 ? "no matching files on the card" : nil
        if let ignored { p.append(ignored) }
        return p
    }
}
