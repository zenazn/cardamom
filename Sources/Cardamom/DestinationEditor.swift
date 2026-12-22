import CardamomCore
import SwiftUI

enum EditorResult {
    case save(Destination)
    case delete
}

struct DestinationEditor: View {
    @Environment(\.dismiss) private var dismiss
    let source: Source
    let original: Destination
    let sampleFiles: [CardFile]
    let onDone: (EditorResult) -> Void

    @State private var dest: Destination
    @State private var confirmDelete = false

    init(source: Source, original: Destination, sampleFiles: [CardFile], onDone: @escaping (EditorResult) -> Void) {
        self.source = source
        self.original = original
        self.sampleFiles = sampleFiles
        self.onDone = onDone
        _dest = State(initialValue: original)
    }

    private var isNew: Bool { !source.destinations.contains { $0.id == original.id } }
    private var canSave: Bool {
        !dest.effectiveKinds.isEmpty && (dest.type == .photos || !dest.folderPath.isEmpty)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $dest.name, prompt: Text(dest.type == .photos ? "Apple Photos" : "e.g. NAS mirror"))
                    if dest.type == .folder {
                        LabeledContent("Folder") {
                            HStack {
                                Text(dest.folderPath.isEmpty ? "None" : (dest.folderPath as NSString).abbreviatingWithTildeInPath)
                                    .foregroundStyle(dest.folderPath.isEmpty ? .secondary : .primary)
                                    .lineLimit(1).truncationMode(.middle)
                                Button("Choose…", action: chooseFolder)
                            }
                        }
                    } else {
                        TextField("Album", text: $dest.photosAlbum, prompt: Text("Optional"))
                    }
                }

                Section {
                    Picker("Used by", selection: $dest.scope) {
                        Text("Every computer").tag(Scope.everyComputer)
                        Text("Only this Mac").tag(Scope.thisMac)
                    }
                    .disabled(!dest.canBeShared)
                } footer: {
                    Text(scopeHint)
                }

                Section {
                    ForEach(Destination.allowedKinds(for: dest.type), id: \.self) { kind in
                        Toggle(kindTitle(kind), isOn: Binding(
                            get: { dest.kinds.contains(kind) },
                            set: { if $0 { dest.kinds.insert(kind) } else { dest.kinds.remove(kind) } }))
                    }
                } header: {
                    Text("File Types")
                } footer: {
                    if dest.type == .photos {
                        Text("RAW files are never added to Apple Photos.")
                    }
                }

                if dest.type == .folder {
                    Section {
                        Picker("Subfolders", selection: presetBinding) {
                            ForEach(Destination.templatePresets, id: \.template) { Text($0.label).tag(Optional($0.template)) }
                            Text("Custom").tag(String?.none)
                        }
                        TextField("Pattern", text: $dest.template, prompt: Text("none"))
                            .font(.body.monospaced())
                        if let preview {
                            LabeledContent("Example") {
                                Text(preview).font(.callout.monospaced()).foregroundStyle(.secondary)
                                    .lineLimit(2).truncationMode(.middle)
                            }
                        }
                    } header: {
                        Text("Organize")
                    } footer: {
                        Text("Tokens: {dcim} folder below DCIM · {path} folder on the card · {YYYY} {MM} {DD} date taken · {kind} · {source}. File names are kept as they are.")
                    }

                    Section {
                        Toggle(isOn: $dest.restoreMissing) {
                            Text("Keep in sync")
                            Text(dest.restoreMissing
                                 ? "If a file later goes missing from this folder, it's copied again while it's still on the card. Good for an archive mirror."
                                 : "Each file is imported once. Move, rename or delete the copies freely — they won't come back.")
                        }
                        Toggle(isOn: $dest.verify) {
                            Text("Verify copies")
                            Text("Read each copy back and compare it with the card. Slower.")
                        }
                    }
                }

                if !isNew {
                    Section {
                        Button("Delete Destination…", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .formStyle(.grouped)

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add" : "Save") {
                    var d = dest
                    d.name = d.name.trimmingCharacters(in: .whitespaces)
                    if d.name.isEmpty {
                        d.name = d.type == .photos ? "Apple Photos" : (d.folderPath as NSString).lastPathComponent
                    }
                    onDone(.save(d))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
            .padding(14)
        }
        .frame(width: 520, height: dest.type == .folder ? 640 : 400)
        .confirmationDialog("Delete this destination?", isPresented: $confirmDelete) {
            Button("Delete Destination", role: .destructive) { onDone(.delete); dismiss() }
        } message: {
            Text(original.scope == .everyComputer
                 ? "The rule is removed on every computer that uses these cards. To stop using it on this Mac only, turn it off instead. Files already copied stay where they are."
                 : "Only the rule is removed. Files already copied stay where they are.")
        }
    }

    private var scopeHint: String {
        if !dest.canBeShared { return "A folder on this Mac's own disk can't be used by other computers." }
        switch (dest.scope, dest.type) {
        case (.everyComputer, .photos):
            return "Choose this if your computers share one iCloud Photos library. A photo imported by one of them counts for all."
        case (.everyComputer, .folder):
            return "The rule travels on the card. A file copied by one computer counts for all, so this must be the same place everywhere, like a NAS."
        case (.thisMac, _):
            return "Other computers don't use this rule. They can see on the card whether this Mac still needs files."
        }
    }

    private func kindTitle(_ kind: FileKind) -> String {
        switch kind {
        case .raw: return "RAW (ARW, DNG, CR3, NEF…)"
        case .jpeg: return "JPEG"
        case .heif: return "HEIF (HIF, HEIC)"
        case .video: return "Video"
        case .other: return "Other files (camera settings, sidecars, thumbnails)"
        }
    }

    private var presetBinding: Binding<String?> {
        Binding(get: { Destination.templatePresets.first { $0.template == dest.template }?.template },
                set: { if let t = $0 { dest.template = t } })
    }

    private var preview: String? {
        let kinds = dest.effectiveKinds
        guard let f = sampleFiles.last(where: { kinds.contains($0.kind) }) else { return nil }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(f.mtime)))
        let dir = Template.expand(dest.template, file: f, sourceName: source.name,
                                  date: DateParts(year: c.year ?? 2026, month: c.month ?? 1, day: c.day ?? 1))
        return "\(f.name) → " + (dir.isEmpty ? f.name : "\(dir)/\(f.name)")
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if !dest.folderPath.isEmpty { panel.directoryURL = URL(fileURLWithPath: dest.folderPath) }
        if panel.runModal() == .OK, let url = panel.url {
            dest.folderPath = url.path
            if !dest.canBeShared { dest.scope = .thisMac } else if isNew { dest.scope = .everyComputer }
        }
    }
}
