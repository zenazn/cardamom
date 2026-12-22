import CardamomCore
import SwiftUI

extension Color {
    /// Cardamom-pod green.
    static let pod = Color(red: 0.33, green: 0.56, blue: 0.27)
}

@main
struct CardamomApp: App {
    @StateObject private var model = AppModel()

    init() { PhotosDiagnostics.runIfRequested() }

    var body: some Scene {
        Window("Cardamom", id: "main") {
            RootView()
                .environmentObject(model)
                .tint(.pod)
                .frame(minWidth: 760, minHeight: 520)
        }
        .defaultSize(width: 940, height: 680)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Source") { model.createSource(named: "", for: nil) }
                    .keyboardShortcut("n")
            }
            CommandGroup(before: .sidebar) {
                Button("Refresh") { model.refresh() }
                    .keyboardShortcut("r")
                Divider()
            }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        NavigationSplitView {
            Sidebar()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            switch model.selection {
            case .source(let id):
                if model.source(id) != nil {
                    SourceDetail(sourceID: id).id(id)
                } else { Welcome() }
            case .card(let id):
                if let card = model.cards.first(where: { $0.id == id }) {
                    NewCardView(card: card).id(id)
                } else { Welcome() }
            case nil:
                Welcome()
            }
        }
        .toolbar {
            Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .keyboardShortcut("r", modifiers: .control) // ⌘R is in the View menu
                .help("Check cards and destinations again, and reconnect network drives (⌘R)")
        }
    }
}

struct Sidebar: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List(selection: $model.selection) {
            if !model.newCards.isEmpty {
                Section("New Cards") {
                    ForEach(model.newCards) { card in
                        Label {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(card.name)
                                Text("Needs setup").font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "sdcard.fill").foregroundStyle(.orange)
                        }
                        .tag(Selection.card(card.id))
                    }
                }
            }
            Section("Sources") {
                ForEach(model.config.sources) { source in
                    SourceRow(source: source, cards: model.cards(for: source.id))
                        .tag(Selection.source(source.id))
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                Button { model.createSource(named: "", for: nil) } label: {
                    Label("New Source", systemImage: "plus")
                }
                .buttonStyle(.borderless)
                Spacer()
            }
            .padding(10)
        }
    }
}

struct SourceRow: View {
    let source: Source
    let cards: [Card]

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(source.name)
                if let card = cards.first {
                    CardStatusLine(card: card)
                } else {
                    Text("No card").font(.caption).foregroundStyle(.tertiary)
                }
            }
        } icon: {
            Image(systemName: "camera.fill")
                .foregroundStyle(cards.isEmpty ? Color.secondary : Color.pod)
        }
    }
}

/// One-line status for the sidebar; observes the card so it stays live.
struct CardStatusLine: View {
    @ObservedObject var card: Card

    var body: some View {
        Group {
            if card.importing { Text("Importing…") }
            else if card.planning || card.scanning { Text("Checking \(card.name)…") }
            else if card.todoCount > 0 { Text("\(card.name) · \(card.todoCount) to import") }
            else { Text("\(card.name) · up to date") }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

struct Welcome: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 128, height: 128)
            Text("Cardamom").font(.largeTitle.bold())
            Text("Plug in a camera card to set it up,\nor create a source and add its rules first.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("New Source") { model.createSource(named: "", for: nil) }
                .controlSize(.large)
                .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Setup screen for a card Cardamom hasn't seen before.
struct NewCardView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var card: Card
    @State private var name = ""
    @State private var existing: UUID?

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "sdcard.fill")
                .font(.system(size: 56))
                .foregroundStyle(Color.pod)
            Text(card.name).font(.largeTitle.bold())
            Text(summary).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 14) {
                Text("Which camera is this card from?").font(.headline)
                HStack {
                    TextField("Source name", text: $name)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(create)
                    Button("Create Source", action: create)
                        .buttonStyle(.borderedProminent)
                }
                if !model.config.sources.isEmpty {
                    Divider()
                    HStack {
                        Picker("Or use the rules of", selection: $existing) {
                            Text("Choose…").tag(UUID?.none)
                            ForEach(model.config.sources) { Text($0.name).tag(UUID?.some($0.id)) }
                        }
                        Button("Use") { if let existing { model.attach(card, to: existing) } }
                            .disabled(existing == nil)
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: 440)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))

            if let error = card.error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
            }
            Text("Cardamom writes one small folder, “.cardamom”, onto the card to remember what it has imported.\nIt never deletes or changes anything else on the card.")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { if name.isEmpty { name = card.cameraModel ?? card.name } }
    }

    private var summary: String {
        var parts = [formatBytes(card.capacity)]
        let photos = card.count(.raw, .jpeg, .heif), videos = card.count(.video)
        if photos > 0 { parts.append("\(photos.formatted()) photos") }
        if videos > 0 { parts.append("\(videos.formatted()) videos") }
        if let m = card.cameraModel { parts.append(m) }
        return parts.joined(separator: " · ")
    }

    private func create() { model.createSource(named: name.trimmingCharacters(in: .whitespaces), for: card) }
}
