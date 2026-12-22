import CardamomCore
import SwiftUI

struct SourceDetail: View {
    @EnvironmentObject var model: AppModel
    let sourceID: UUID
    @State private var editing: Destination?
    @State private var confirmDelete = false

    private var source: Source { model.source(sourceID) ?? Source(name: "") }

    private func binding<T>(_ keyPath: WritableKeyPath<Source, T>) -> Binding<T> {
        Binding(get: { source[keyPath: keyPath] },
                set: { var s = source; s[keyPath: keyPath] = $0; model.updateSource(s) })
    }

    var body: some View {
        let cards = model.cards(for: sourceID)
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    Image(systemName: "camera.fill")
                        .font(.title)
                        .foregroundStyle(Color.pod)
                    TextField("Source name", text: binding(\.name))
                        .textFieldStyle(.plain)
                        .font(.largeTitle.bold())
                }

                if cards.isEmpty {
                    Label("No card connected. Rules can still be edited; they apply the next time a card from this source is inserted.",
                          systemImage: "sdcard")
                        .foregroundStyle(.secondary)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                } else {
                    ForEach(cards) { CardBanner(card: $0) }
                }

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Destinations").font(.title2.bold())
                        Spacer()
                        Menu {
                            Button { add(.folder) } label: { Label("Folder…", systemImage: "folder") }
                            Button { add(.photos) } label: { Label("Apple Photos", systemImage: "photo.on.rectangle.angled") }
                        } label: {
                            Label("Add Destination", systemImage: "plus")
                        }
                        .fixedSize()
                    }
                    if source.destinations.isEmpty {
                        Text("No destinations yet. Add a folder (an archive mirror, a RAW working folder…) or Apple Photos. Each file on the card goes to every destination whose file types match.")
                            .foregroundStyle(.secondary)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
                    }
                    ForEach(source.destinations) { dest in
                        DestinationRow(source: source, dest: dest, card: cards.first,
                                       onEdit: { editing = dest },
                                       onToggle: { on in
                                           var s = source
                                           if let i = s.destinations.firstIndex(where: { $0.id == dest.id }) { s.destinations[i].enabled = on }
                                           model.updateSource(s)
                                       })
                    }
                }

                if let card = cards.first { OtherComputers(card: card) }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Options").font(.title2.bold())
                    Toggle("Import automatically when a card is inserted", isOn: binding(\.autoImport))
                    Toggle("Eject the card after a successful import", isOn: binding(\.ejectWhenDone))
                }

                HStack {
                    Spacer()
                    Button("Delete Source…", role: .destructive) { confirmDelete = true }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(26)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $editing) { dest in
            DestinationEditor(source: source, original: dest, sampleFiles: cards.first?.files ?? []) { result in
                var s = source
                switch result {
                case .save(let d):
                    if let i = s.destinations.firstIndex(where: { $0.id == d.id }) { s.destinations[i] = d } else { s.destinations.append(d) }
                case .delete:
                    s.destinations.removeAll { $0.id == dest.id }
                }
                model.updateSource(s)
            }
        }
        .confirmationDialog("Delete “\(source.name)” and its rules?", isPresented: $confirmDelete) {
            Button("Delete Source", role: .destructive) { model.deleteSource(sourceID) }
        } message: {
            Text("Only the rules on this Mac are removed. Other computers keep theirs, and no photos are deleted anywhere.")
        }
    }

    private func add(_ type: DestinationType) {
        switch type {
        case .folder:
            editing = Destination(name: "", type: .folder, kinds: [.raw, .jpeg, .heif, .video])
        case .photos:
            var d = Destination(name: "Apple Photos", type: .photos, kinds: [.jpeg, .heif])
            d.template = ""
            editing = d
        }
    }
}

/// The connected card: what's on it and the big import button.
struct CardBanner: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var card: Card
    @State private var showPreview = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: "sdcard.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(Color.pod)
                VStack(alignment: .leading, spacing: 3) {
                    Text(card.name).font(.title3.bold())
                    Text(contents).foregroundStyle(.secondary).font(.callout)
                }
                Spacer()
                if card.importing {
                    Button("Stop") { model.cancelImport(card) }.controlSize(.large)
                } else {
                    Button { model.eject(card) } label: { Image(systemName: "eject.fill") }
                        .controlSize(.large)
                        .help("Eject \(card.name)")
                    Button("Preview…") { showPreview = true }
                        .controlSize(.large)
                        .disabled(card.scanning || card.plans.isEmpty)
                        .help("See exactly what would be copied where, without copying anything")
                    Button { model.startImport(card) } label: {
                        Label(card.todoCount > 0 ? "Import \(card.todoCount.formatted()) Files" : "Import", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(card.planning || card.scanning || card.todoCount == 0)
                    .keyboardShortcut(.defaultAction)
                }
            }
            status
            if let error = card.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
            }
        }
        .padding(16)
        .background(Color.pod.opacity(0.10), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.pod.opacity(0.25)))
        .sheet(isPresented: $showPreview) { PreviewSheet(card: card).environmentObject(model) }
        .onChange(of: card.planning) { _, planning in
            if !planning, model.debugShowPreview { model.debugShowPreview = false; showPreview = true }
        }
    }

    private var contents: String {
        var parts: [String] = []
        for (kind, noun) in [(FileKind.raw, "RAW"), (.jpeg, "JPEG"), (.heif, "HEIF"), (.video, "video")] {
            let n = card.count(kind)
            if n > 0 { parts.append("\(n.formatted()) \(noun)") }
        }
        if parts.isEmpty { parts.append(card.scanning ? "Reading card…" : "No photos") }
        if let m = card.cameraModel { parts.append(m) }
        parts.append(formatBytes(card.capacity))
        return parts.joined(separator: " · ")
    }

    /// Time until the slowest destination finishes.
    private var overallETA: String? {
        let etas: [Double] = card.progress.compactMap { id, p in
            guard p.state == .running, let r = card.rates[id], r > 1 else { return nil }
            return Double(p.totalBytes - p.doneBytes) / r
        }
        guard let secs = etas.max() else { return nil }
        if secs < 60 { return "less than a minute left" }
        if secs < 3600 { return "about \(Int((secs / 60).rounded())) min left" }
        return "about \(Int(secs / 3600)) h \(Int(secs.truncatingRemainder(dividingBy: 3600) / 60)) min left"
    }

    private var waitingComputers: String? {
        let names = Set(card.elsewhere.filter { $0.waiting > 0 }.map { "“\($0.computer.name)”" }).sorted()
        return names.isEmpty ? nil : "\(names.formatted()) still need\(names.count == 1 ? "s" : "") files from it"
    }

    @ViewBuilder private var status: some View {
        if card.importing {
            let all = card.progress.values
            let total = all.reduce(Int64(0)) { $0 + $1.totalBytes }
            let done = all.reduce(Int64(0)) { $0 + $1.doneBytes }
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: total > 0 ? min(1, Double(done) / Double(total)) : 0)
                Text("Importing — \(formatBytes(done)) of \(formatBytes(total))\(overallETA.map { " · \($0)" } ?? "")")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
        } else if card.scanning || card.planning {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking what's new…").font(.callout).foregroundStyle(.secondary)
            }
        } else if card.plans.isEmpty {
            EmptyView()
        } else if card.todoCount == 0 {
            let skipped = card.plans.filter { $0.unavailable != nil && !$0.todo.isEmpty }.count
            if skipped > 0 {
                Label("Nothing to import right now — \(skipped) destination\(skipped == 1 ? " is" : "s are") unavailable.", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange).font(.callout)
            } else if let waiting = waitingComputers {
                Label("This Mac has everything it wants, but \(waiting). Don't erase the card yet.", systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.orange).font(.callout)
            } else {
                Label("Everything on this card has been imported.", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Color.pod).font(.callout)
            }
        } else {
            Text("\(card.todoCount.formatted()) copies to make · \(formatBytes(card.todoBytes))")
                .font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct DestinationRow: View {
    @EnvironmentObject var model: AppModel
    let source: Source
    let dest: Destination
    let card: Card?
    let onEdit: () -> Void
    let onToggle: (Bool) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: dest.type == .photos ? "photo.on.rectangle.angled" : (dest.folderPath.hasPrefix("/Volumes/") ? "externaldrive.fill" : "folder.fill"))
                .font(.title2)
                .foregroundStyle(dest.enabled ? Color.pod : Color.secondary)
                .frame(width: 30)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(dest.name.isEmpty ? "Untitled" : dest.name).font(.headline)
                    ForEach(FileKind.allCases.filter { dest.effectiveKinds.contains($0) }, id: \.self) { k in
                        Text(k.label)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(.quaternary, in: Capsule())
                    }
                    Label(dest.scope == .everyComputer ? "Every computer" : "This Mac",
                          systemImage: dest.scope == .everyComputer ? "network" : "laptopcomputer")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if dest.enabled, let card {
                    DestinationStatus(card: card, dest: dest)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: Binding(get: { dest.enabled }, set: onToggle))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .help("Use this rule on this Mac")
            Menu {
                Button("Edit…", action: onEdit)
                if dest.type == .folder, !dest.folderPath.isEmpty {
                    Button("Show in Finder") { NSWorkspace.shared.open(URL(fileURLWithPath: dest.folderPath)) }
                }
                if let card, dest.enabled {
                    Divider()
                    Button("Mark Everything on \(card.name) as Imported") { model.markAllDone(card, dest: dest.id) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator.opacity(0.6)))
        .opacity(dest.enabled ? 1 : 0.6)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onEdit)
    }

    private var subtitle: String {
        switch dest.type {
        case .photos:
            return dest.photosAlbum.isEmpty ? "Photos library" : "Photos library · album “\(dest.photosAlbum)”"
        case .folder:
            if dest.folderPath.isEmpty { return "No folder chosen" }
            let path = (dest.folderPath as NSString).abbreviatingWithTildeInPath
            return dest.template.isEmpty ? path : "\(path)/\(dest.template)"
        }
    }
}

/// Live per-destination status: plan summary, progress, or the last run's outcome.
struct DestinationStatus: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var card: Card
    let dest: Destination
    @State private var showFailures = false

    var body: some View {
        let plan = card.plans.first { $0.dest.id == dest.id }
        if card.importing, let p = card.progress[dest.id] {
            switch p.state {
            case .waiting:
                Text("Waiting…").font(.callout).foregroundStyle(.secondary)
            case .running:
                VStack(alignment: .leading, spacing: 3) {
                    ProgressView(value: p.fraction)
                    Text("\(p.doneFiles.formatted()) of \(p.totalFiles.formatted()) files · \(formatBytes(p.doneBytes)) of \(formatBytes(p.totalBytes)) · \(Int(p.fraction * 100))%\(p.current.isEmpty ? "" : " · \(p.current)")")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    if let line = speedAndETA(rate: card.rates[dest.id], remaining: p.totalBytes - p.doneBytes) {
                        Text(line).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                }
            case .finished:
                Label(p.totalFiles == 0 ? "Nothing new" : "Done — \(p.copied.formatted()) imported", systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(Color.pod)
            case .stopped:
                Label(p.note ?? "Stopped", systemImage: "exclamationmark.circle.fill")
                    .font(.callout).foregroundStyle(.orange)
            }
        } else if card.planning || card.scanning {
            Text("Checking…").font(.callout).foregroundStyle(.secondary)
        } else if let plan {
            VStack(alignment: .leading, spacing: 4) {
                if let volume = plan.missingVolume, model.connecting.contains(volume) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Connecting to \((volume as NSString).lastPathComponent)…").foregroundStyle(.secondary)
                    }
                } else if let expected = plan.expectedHere {
                    Label("Is this the right \(dest.type == .photos ? "library" : "folder")? — skipped for now", systemImage: "questionmark.circle.fill")
                        .foregroundStyle(.orange)
                    Text("Another computer imported \(expected.formatted()) file\(expected == 1 ? "" : "s") from this card here, but \(expected == 1 ? "it isn't" : "none of them are") in this \(dest.type == .photos ? "Photos library" : "folder") on this Mac. It may be a different \(dest.type == .photos ? "library" : "drive with the same name").")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("It's the Right One") { model.confirm(dest.id) }
                        .controlSize(.small)
                } else if let why = plan.unavailable {
                    HStack(spacing: 10) {
                        Label("\(why) — skipped for now\(plan.todo.isEmpty ? "" : " (\(plan.todo.count.formatted()) waiting)")", systemImage: "exclamationmark.circle.fill")
                            .foregroundStyle(.orange)
                        if let volume = plan.missingVolume, model.address(of: volume) != nil {
                            Button("Connect") { model.connect(volume, interactive: true) }
                                .controlSize(.small)
                        }
                    }
                    if let hint = connectHint(plan) {
                        Text(hint).font(.caption).foregroundStyle(.secondary)
                    }
                } else if plan.matching == 0 {
                    Text("No matching files on this card").foregroundStyle(.secondary)
                } else if plan.todo.isEmpty {
                    Label("All \(plan.matching.formatted()) files imported", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(Color.pod)
                } else {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.pod)
                        Text("\(plan.todo.count.formatted()) new · \(formatBytes(plan.todoBytes))").fontWeight(.medium)
                        if plan.alreadyThere > 0 {
                            Text("· \(plan.alreadyThere.formatted()) already imported").foregroundStyle(.secondary)
                        }
                    }
                }
                if let last = card.lastRun[dest.id], !last.failures.isEmpty {
                    Button {
                        showFailures = true
                    } label: {
                        Label("\(last.failures.count) failed in the last import", systemImage: "xmark.octagon.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.red)
                    .popover(isPresented: $showFailures) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(last.failures.enumerated()), id: \.offset) { _, f in
                                    VStack(alignment: .leading) {
                                        Text(f.file).font(.callout.monospaced())
                                        Text(f.error).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .padding(14)
                        }
                        .frame(width: 420)
                        .frame(maxHeight: 320)
                    }
                }
            }
            .font(.callout)
        }
    }

    private func connectHint(_ plan: DestinationPlan) -> String? {
        guard let volume = plan.missingVolume else { return nil }
        if let error = model.connectErrors[volume] { return error }
        guard let address = model.address(of: volume) else {
            return "If this is a network drive, connect to it once in Finder. Cardamom will reconnect it by itself from then on."
        }
        // An address another computer added; ask before using it.
        return model.config.servers[volume] == nil ? "Another computer uses \(address.absoluteString)" : nil
    }
}

/// What other computers still want from this card for themselves.
struct OtherComputers: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var card: Card

    var body: some View {
        if !card.elsewhere.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("Other Computers").font(.title2.bold())
                ForEach(card.elsewhere) { e in
                    HStack(alignment: .top, spacing: 14) {
                        Image(systemName: "laptopcomputer")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                            .frame(width: 30)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(e.name) on “\(e.computer.name)”").font(.headline)
                            Group {
                                if e.matching == 0 {
                                    Text("No matching files on this card").foregroundStyle(.secondary)
                                } else if e.waiting == 0 {
                                    Label("All \(e.matching.formatted()) files imported", systemImage: "checkmark.circle.fill")
                                        .foregroundStyle(Color.pod)
                                } else {
                                    Label("\(e.waiting.formatted()) of \(e.matching.formatted()) files not imported yet", systemImage: "clock.fill")
                                        .foregroundStyle(.orange)
                                }
                            }
                            .font(.callout)
                            Text("Last used there \(Date(timeIntervalSince1970: TimeInterval(e.computer.lastSeen)).formatted(.relative(presentation: .named)))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Menu {
                            Button("Forget “\(e.computer.name)”") { model.forgetComputer(e.computer.id, on: card) }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Stop waiting for this computer. It comes back if the card is used there again.")
                    }
                    .padding(14)
                    .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }
}
