import SwiftUI
import UIKit

struct TVHomeView: View {
    @EnvironmentObject private var library: TVLibrary
    @State private var selectedTab = 0
    @State private var installURL = ""
    var body: some View {
        TabView(selection: $selectedTab) {
            TVAppsView().tabItem { Label("Apps", systemImage: "square.grid.2x2") }.tag(0)
            TVInstallView(url: $installURL).tabItem { Label("Install from…", systemImage: "arrow.down.circle") }.tag(1)
            TVSettingsView().tabItem { Label("Settings", systemImage: "gearshape") }.tag(2)
#if DEBUG
            TVCrashLogsView().tabItem { Label("Logs", systemImage: "doc.text.magnifyingglass") }.tag(4)
#endif
        }
        .overlay {
            if let name = library.launchingName {
                ZStack {
                    Color.black.opacity(0.72).ignoresSafeArea()
                    VStack(spacing: 28) {
                        ProgressView().controlSize(.large)
                        Text(name).font(.title2.bold())
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: library.launchingName)
        .alert("TVContainer", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("OK") { library.error = nil }
        } message: { Text(library.error ?? "") }
        .onOpenURL { url in
            if let folder = TVTopShelfLaunchFolder(url) {
                selectedTab = 0
                library.launchFromTopShelf(folder)
                return
            }
            guard url.scheme?.lowercased() == "tvcontainer", url.host == "install",
                  let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value else { return }
            installURL = value
            selectedTab = 1
        }
    }
}

/// One slot on the Apps home screen: either a single guest app or a folder
/// of guest apps. Persisted as JSON in UserDefaults so the user's ordering
/// and folders survive relaunches and updates.
struct TVHomeItem: Codable, Identifiable, Equatable {
    var id: String
    var isFolder: Bool
    var name: String?
    var appIDs: [String]?

    static func app(_ id: String) -> TVHomeItem {
        TVHomeItem(id: id, isFolder: false, name: nil, appIDs: nil)
    }

    static func folder(id: String, name: String, appIDs: [String]) -> TVHomeItem {
        TVHomeItem(id: id, isFolder: true, name: name, appIDs: appIDs)
    }
}

final class TVHomeLayoutStore: ObservableObject {
    @Published private(set) var items: [TVHomeItem] = []
    private let defaultsKey = "tvHome.layout.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let decoded = try? JSONDecoder().decode([TVHomeItem].self, from: data) {
            items = decoded
        }
    }

    /// Drop apps that no longer exist, dissolve folders left with fewer
    /// than two apps, de-duplicate, and append newly installed apps at the
    /// end. Called whenever the installed-app list changes, which also
    /// covers delete cleanup.
    func reconcile(apps: [TVGuest]) {
        let valid = Set(apps.map(\.id))
        var seen = Set<String>()
        var result: [TVHomeItem] = []
        for item in items {
            if item.isFolder {
                let members = (item.appIDs ?? []).filter { valid.contains($0) && seen.insert($0).inserted }
                if members.count >= 2 {
                    result.append(.folder(id: item.id, name: item.name ?? "Folder", appIDs: members))
                } else if let only = members.first {
                    result.append(.app(only))
                }
            } else if valid.contains(item.id), seen.insert(item.id).inserted {
                result.append(.app(item.id))
            }
        }
        for app in apps where seen.insert(app.id).inserted {
            result.append(.app(app.id))
        }
        if result != items {
            items = result
            save()
        }
    }

    func swap(_ firstID: String, with secondID: String) {
        guard let first = items.firstIndex(where: { $0.id == firstID }),
              let second = items.firstIndex(where: { $0.id == secondID }),
              first != second else { return }
        items.swapAt(first, second)
        save()
    }

    /// Stack a carried app onto another app (creating a folder at the
    /// target's position) or into an existing folder. Returns the folder's
    /// id, or nil when the carried item is itself a folder.
    func stack(carriedID: String, onto targetID: String) -> String? {
        guard let carried = items.first(where: { $0.id == carriedID }), !carried.isFolder,
              let target = items.first(where: { $0.id == targetID }), carriedID != targetID else { return nil }
        var next = items.filter { $0.id != carriedID }
        guard let targetIndex = next.firstIndex(where: { $0.id == targetID }) else { return nil }
        if target.isFolder {
            var members = target.appIDs ?? []
            if !members.contains(carriedID) { members.append(carriedID) }
            next[targetIndex] = .folder(id: target.id, name: target.name ?? "Folder", appIDs: members)
            items = next
            save()
            return target.id
        }
        let folderID = UUID().uuidString
        next[targetIndex] = .folder(id: folderID, name: defaultFolderName(), appIDs: [targetID, carriedID])
        items = next
        save()
        return folderID
    }

    func renameFolder(_ folderID: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = items.firstIndex(where: { $0.id == folderID && $0.isFolder }) else { return }
        items[index].name = trimmed
        save()
    }

    /// Replace a folder with its apps, in place and in order.
    func dissolveFolder(_ folderID: String) {
        guard let index = items.firstIndex(where: { $0.id == folderID && $0.isFolder }) else { return }
        let members = items[index].appIDs ?? []
        items.replaceSubrange(index...index, with: members.map { TVHomeItem.app($0) })
        save()
    }

    /// Move one app out of a folder, placing it right after the folder. A
    /// folder left with a single app dissolves into that app.
    func moveOut(appID: String, from folderID: String) {
        guard let index = items.firstIndex(where: { $0.id == folderID && $0.isFolder }) else { return }
        var members = items[index].appIDs ?? []
        guard members.contains(appID) else { return }
        members.removeAll { $0 == appID }
        var replacement: [TVHomeItem]
        if members.count >= 2 {
            replacement = [.folder(id: folderID, name: items[index].name ?? "Folder", appIDs: members), .app(appID)]
        } else if let only = members.first {
            replacement = [.app(only), .app(appID)]
        } else {
            replacement = [.app(appID)]
        }
        items.replaceSubrange(index...index, with: replacement)
        save()
    }

    func removeApp(_ appID: String) {
        var result: [TVHomeItem] = []
        for item in items {
            if item.isFolder {
                let members = (item.appIDs ?? []).filter { $0 != appID }
                if members.count >= 2 {
                    result.append(.folder(id: item.id, name: item.name ?? "Folder", appIDs: members))
                } else if let only = members.first {
                    result.append(.app(only))
                }
            } else if item.id != appID {
                result.append(item)
            }
        }
        if result != items {
            items = result
            save()
        }
    }

    private func defaultFolderName() -> String {
        let existing = Set(items.filter(\.isFolder).compactMap(\.name))
        if !existing.contains("Folder") { return "Folder" }
        var number = 2
        while existing.contains("Folder \(number)") { number += 1 }
        return "Folder \(number)"
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

/// The Apps page replicates the tvOS Home Screen: 400×240 tiles in a
/// four-column grid, the name shown only on the focused tile, the focused
/// app's artwork as the blurred backdrop, and a tap launching the app
/// directly. Long-press offers Edit Home Screen first (jiggle, drag to
/// reorder, stack onto another app to make a folder) and the app info
/// item last.
struct TVAppsView: View {
    @EnvironmentObject private var library: TVLibrary
    @StateObject private var layout = TVHomeLayoutStore()
    @State private var pendingDeletion: TVGuest?
    @State private var detailApp: TVGuest?
    @FocusState private var focusedID: String?
    @State private var editing = false
    @State private var carriedID: String?
    @State private var stackCandidateID: String?
    @State private var candidateDirection: MoveCommandDirection?
    @State private var jiggle = false
    @State private var openFolderID: String?
    @FocusState private var folderFocusedID: String?
    @State private var renamingFolderID: String?
    @State private var detailFolderID: String?
    @State private var renameText = ""
    @FocusState private var renameFocused: Bool

    private var appByID: [String: TVGuest] {
        Dictionary(uniqueKeysWithValues: library.apps.map { ($0.id, $0) })
    }

    private var focusedItem: TVHomeItem? {
        layout.items.first { $0.id == focusedID } ?? layout.items.first
    }

    private var focusedApp: TVGuest? {
        guard let item = focusedItem else { return library.apps.first }
        if item.isFolder {
            return (item.appIDs ?? []).compactMap { appByID[$0] }.first ?? library.apps.first
        }
        return appByID[item.id] ?? library.apps.first
    }

    private var detailFolder: TVHomeItem? {
        guard let detailFolderID else { return nil }
        return layout.items.first { $0.id == detailFolderID && $0.isFolder }
    }

    private var openFolder: TVHomeItem? {
        guard let openFolderID else { return nil }
        return layout.items.first { $0.id == openFolderID && $0.isFolder }
    }

    private var editHint: String {
        if carriedID == nil {
            return "Edit Home Screen — select an app to pick it up · Press Menu to finish"
        }
        if let candidateID = stackCandidateID,
           let candidate = layout.items.first(where: { $0.id == candidateID }) {
            return candidate.isFolder
                ? "Select to add to the folder · Press the same direction again to swap places"
                : "Select to create a folder · Press the same direction again to swap places"
        }
        return "Move with the remote · Select again to drop · Press Menu to finish"
    }

    var body: some View {
        ZStack {
            backdrop
            if library.apps.isEmpty {
                VStack(spacing: 24) {
                    Image(systemName: "appletv").font(.system(size: 90))
                    Text("Make room for your apps").font(.title2.bold())
                    Text("Import a signing certificate in Settings, then choose Install from….")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(TVHomeTileMetrics.artworkWidth),
                                                                 spacing: TVHomeTileMetrics.columnSpacing),
                                              count: TVHomeTileMetrics.columns),
                              spacing: TVHomeTileMetrics.rowSpacing) {
                        ForEach(Array(layout.items.enumerated()), id: \.element.id) { index, item in
                            tile(item, index: index)
                        }
                    }
                    .padding(.horizontal, 100)
                    .padding(.top, 84)
                    .padding(.bottom, 96)
                }
                .disabled(openFolderID != nil || renamingFolderID != nil || detailFolderID != nil)
            }
            if editing {
                VStack {
                    Text(editHint)
                        .font(.callout.weight(.semibold))
                        .padding(.horizontal, 36)
                        .padding(.vertical, 18)
                        .background(.regularMaterial, in: Capsule())
                    Spacer()
                }
                .padding(.top, 28)
                .transition(.opacity)
            }
            if let folder = openFolder {
                folderOverlay(folder)
            }
            if renamingFolderID != nil {
                renameOverlay
            }
            if let folder = detailFolder {
                folderInfoOverlay(folder)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: editing)
        .animation(.easeInOut(duration: 0.25), value: openFolderID)
        .onAppear { layout.reconcile(apps: library.apps) }
        .onChange(of: library.apps.map(\.id)) { _, _ in
            layout.reconcile(apps: library.apps)
            if openFolderID != nil, openFolder == nil { openFolderID = nil }
            if let focusedID, !layout.items.contains(where: { $0.id == focusedID }) {
                self.focusedID = layout.items.first?.id
            }
        }
        .onChange(of: editing) { _, isEditing in
            if isEditing {
                jiggle = false
                withAnimation(.easeInOut(duration: 0.13).repeatForever(autoreverses: true)) {
                    jiggle = true
                }
            } else {
                withAnimation(.easeOut(duration: 0.15)) { jiggle = false }
            }
        }
        .onMoveCommand(perform: editing && carriedID != nil ? { handleMove($0) } : nil)
        .onExitCommand(perform: editing || openFolderID != nil || renamingFolderID != nil || detailFolderID != nil ? { handleExit() } : nil)
        .modifier(TVDeleteAppConfirmation(app: $pendingDeletion) { deleted in
            layout.removeApp(deleted.id)
            if openFolderID != nil, openFolder == nil { openFolderID = nil }
        })
        .fullScreenCover(item: $detailApp) { app in
            TVAppDetailView(app: app)
        }
    }

    // MARK: - Tiles

    @ViewBuilder
    private func tile(_ item: TVHomeItem, index: Int) -> some View {
        Button { handleTap(item) } label: {
            Group {
                if item.isFolder {
                    TVFolderCard(name: item.name ?? "Folder",
                                 apps: (item.appIDs ?? []).compactMap { appByID[$0] },
                                 showName: focusedID == item.id || carriedID == item.id,
                                 rotation: jiggleRotation(item: item, index: index),
                                 lifted: carriedID == item.id,
                                 stackTarget: stackCandidateID == item.id)
                } else if let app = appByID[item.id] {
                    TVGuestCard(app: app,
                                showName: focusedID == item.id || carriedID == item.id,
                                rotation: jiggleRotation(item: item, index: index),
                                lifted: carriedID == item.id,
                                stackTarget: stackCandidateID == item.id)
                }
            }
            .overlay(alignment: .topTrailing) {
                if stackCandidateID == item.id {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 44, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(14)
                        .background(.blue.opacity(0.9), in: Circle())
                        .offset(x: -18, y: 18)
                }
            }
        }
        .buttonStyle(.card)
        .focused($focusedID, equals: item.id)
        .disabled(library.busy || library.launchingName != nil)
        .contextMenu { tileMenu(item) }
    }

    @ViewBuilder
    private func tileMenu(_ item: TVHomeItem) -> some View {
        if editing {
            Button("Done Editing", systemImage: "checkmark") { endEditing() }
            if item.isFolder {
                Button("Rename Folder", systemImage: "pencil") { beginRename(item) }
                Button("Dissolve Folder", systemImage: "rectangle.stack.badge.minus") {
                    layout.dissolveFolder(item.id)
                }
            }
        } else {
            Button("Edit Home Screen", systemImage: "square.and.pencil") { startEditing(item) }
            if item.isFolder {
                Button("Open Folder", systemImage: "folder") { open(item) }
                Button("Rename Folder", systemImage: "pencil") { beginRename(item) }
                Button("Dissolve Folder", systemImage: "rectangle.stack.badge.minus") {
                    layout.dissolveFolder(item.id)
                }
                Button("Folder Info", systemImage: "exclamationmark.circle") { detailFolderID = item.id }
            } else if let app = appByID[item.id] {
                Button("Launch", systemImage: "play.fill") { library.launch(app) }
                    .disabled(library.busy)
                Button("Delete App", systemImage: "trash", role: .destructive) { pendingDeletion = app }
                    .disabled(library.busy)
                Button("App Info", systemImage: "exclamationmark.circle") { detailApp = app }
            }
        }
    }

    private func jiggleRotation(item: TVHomeItem, index: Int) -> Double {
        guard editing, carriedID != item.id else { return 0 }
        return (jiggle ? 1.1 : -1.1) * (index % 2 == 0 ? 1 : -1)
    }

    // MARK: - Folder overlay

    @ViewBuilder
    private func folderOverlay(_ folder: TVHomeItem) -> some View {
        let apps = (folder.appIDs ?? []).compactMap { appByID[$0] }
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 36) {
                HStack(spacing: 32) {
                    Text(folder.name ?? "Folder").font(.title.bold())
                    Spacer()
                    Button("Rename", systemImage: "pencil") { beginRename(folder) }
                    Button("Close", systemImage: "xmark") { openFolderID = nil }
                }
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.fixed(TVHomeTileMetrics.artworkWidth),
                                                                 spacing: TVHomeTileMetrics.columnSpacing),
                                              count: 3),
                              spacing: TVHomeTileMetrics.rowSpacing) {
                        ForEach(apps) { app in
                            Button { library.launch(app) } label: {
                                TVGuestCard(app: app, showName: folderFocusedID == app.id)
                            }
                            .buttonStyle(.card)
                            .focused($folderFocusedID, equals: app.id)
                            .disabled(library.busy || library.launchingName != nil)
                            .contextMenu {
                                Button("Edit Home Screen", systemImage: "square.and.pencil") {
                                    openFolderID = nil
                                    startEditing(folder)
                                }
                                Button("Move Out of Folder", systemImage: "rectangle.portrait.and.arrow.right") {
                                    layout.moveOut(appID: app.id, from: folder.id)
                                    if openFolder == nil {
                                        openFolderID = nil
                                        focusedID = app.id
                                    }
                                }
                                Button("Launch", systemImage: "play.fill") { library.launch(app) }
                                    .disabled(library.busy)
                                Button("Delete App", systemImage: "trash", role: .destructive) {
                                    pendingDeletion = app
                                }
                                .disabled(library.busy)
                                Button("App Info", systemImage: "exclamationmark.circle") { detailApp = app }
                            }
                        }
                    }
                    .padding(.vertical, 12)
                }
            }
            .padding(56)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 36))
            .padding(.horizontal, 110)
            .padding(.vertical, 70)
            .disabled(renamingFolderID != nil)
        }
        .transition(.opacity)
    }

    @ViewBuilder
    private func folderInfoOverlay(_ folder: TVHomeItem) -> some View {
        let apps = (folder.appIDs ?? []).compactMap { appByID[$0] }
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 28) {
                Label(folder.name ?? "Folder", systemImage: "folder").font(.title.bold())
                Text("\(apps.count) apps").foregroundStyle(.secondary)
                ForEach(apps) { app in
                    Text("\(app.name) · \(app.version)").font(.headline)
                }
                HStack(spacing: 36) {
                    Button("Open Folder", systemImage: "folder") {
                        detailFolderID = nil
                        open(folder)
                    }
                    Button("Rename Folder", systemImage: "pencil") {
                        detailFolderID = nil
                        beginRename(folder)
                    }
                    Button("Close", systemImage: "xmark") { detailFolderID = nil }
                }
            }
            .padding(56)
            .frame(maxWidth: 1100, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 36))
            .padding(80)
        }
        .transition(.opacity)
    }

    private var renameOverlay: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 32) {
                Text("Rename Folder").font(.title2.bold())
                TextField("Folder name", text: $renameText)
                    .focused($renameFocused)
                HStack(spacing: 36) {
                    Button("Save") {
                        if let renamingFolderID {
                            layout.renameFolder(renamingFolderID, to: renameText)
                        }
                        renamingFolderID = nil
                    }
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("Cancel", role: .cancel) { renamingFolderID = nil }
                }
            }
            .padding(56)
            .frame(maxWidth: 1000, alignment: .leading)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 36))
            .padding(80)
        }
        .transition(.opacity)
        .onAppear { renameFocused = true }
    }

    // MARK: - Actions

    private func handleTap(_ item: TVHomeItem) {
        if editing {
            editTap(item)
            return
        }
        if item.isFolder {
            open(item)
        } else if let app = appByID[item.id] {
            library.launch(app)
        }
    }

    private func open(_ folder: TVHomeItem) {
        openFolderID = folder.id
        folderFocusedID = (folder.appIDs ?? []).first
    }

    private func startEditing(_ item: TVHomeItem) {
        editing = true
        carriedID = nil
        stackCandidateID = nil
        candidateDirection = nil
        focusedID = item.id
    }

    private func endEditing() {
        editing = false
        carriedID = nil
        stackCandidateID = nil
        candidateDirection = nil
    }

    private func editTap(_ item: TVHomeItem) {
        guard let carriedID else {
            self.carriedID = item.id
            focusedID = item.id
            return
        }
        if carriedID == item.id {
            self.carriedID = nil
            stackCandidateID = nil
            candidateDirection = nil
            return
        }
        if let folderID = layout.stack(carriedID: carriedID, onto: item.id) {
            self.carriedID = nil
            stackCandidateID = nil
            candidateDirection = nil
            focusedID = folderID
        } else {
            // A carried folder cannot stack; dropping it on another tile
            // swaps their places.
            layout.swap(carriedID, with: item.id)
            self.carriedID = nil
            stackCandidateID = nil
            candidateDirection = nil
            focusedID = carriedID
        }
    }

    /// Direction presses while carrying an item: the first press toward a
    /// neighbour highlights it as a stack target (select creates/adds to a
    /// folder), pressing the same direction again swaps places to reorder.
    /// Carried folders swap immediately since they cannot stack.
    private func handleMove(_ direction: MoveCommandDirection) {
        guard editing, let carriedID,
              let carriedIndex = layout.items.firstIndex(where: { $0.id == carriedID }) else { return }
        if let candidateID = stackCandidateID {
            if candidateDirection == direction {
                layout.swap(carriedID, with: candidateID)
                stackCandidateID = nil
                candidateDirection = nil
                focusedID = carriedID
                return
            }
            stackCandidateID = nil
            candidateDirection = nil
            focusedID = carriedID
        }
        let columns = TVHomeTileMetrics.columns
        let column = carriedIndex % columns
        let neighborIndex: Int?
        switch direction {
        case .left: neighborIndex = column > 0 ? carriedIndex - 1 : nil
        case .right: neighborIndex = column < columns - 1 && carriedIndex + 1 < layout.items.count ? carriedIndex + 1 : nil
        case .up: neighborIndex = carriedIndex - columns >= 0 ? carriedIndex - columns : nil
        case .down: neighborIndex = carriedIndex + columns < layout.items.count ? carriedIndex + columns : nil
        @unknown default: neighborIndex = nil
        }
        guard let neighborIndex, layout.items.indices.contains(neighborIndex) else { return }
        let neighbor = layout.items[neighborIndex]
        if layout.items[carriedIndex].isFolder {
            layout.swap(carriedID, with: neighbor.id)
            focusedID = carriedID
        } else {
            stackCandidateID = neighbor.id
            candidateDirection = direction
            focusedID = neighbor.id
        }
    }

    private func handleExit() {
        if renamingFolderID != nil {
            renamingFolderID = nil
        } else if detailFolderID != nil {
            detailFolderID = nil
        } else if openFolderID != nil {
            openFolderID = nil
        } else if editing {
            endEditing()
        }
    }

    private func beginRename(_ folder: TVHomeItem) {
        renameText = folder.name ?? "Folder"
        renamingFolderID = folder.id
    }

    @ViewBuilder private var backdrop: some View {
        ZStack {
            Color.black
            if let icon = focusedApp?.icon {
                Image(uiImage: icon)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 90)
                    .opacity(0.55)
            }
            LinearGradient(colors: [.black.opacity(0.25), .black.opacity(0.72)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .animation(.easeInOut(duration: 0.45), value: focusedApp?.id)
    }
}

struct TVAppDetailView: View {
    let app: TVGuest
    @EnvironmentObject private var library: TVLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDeletion: TVGuest?
    @FocusState private var launchFocused: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            if let icon = app.icon {
                Image(uiImage: icon).resizable().scaledToFill()
                    .frame(width: TVHomeTileMetrics.artworkWidth, height: TVHomeTileMetrics.artworkHeight)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: TVHomeTileMetrics.cornerRadius))
            } else {
                Image(systemName: "app.fill").font(.system(size: 90)).foregroundStyle(.blue)
            }
            Text(app.name).font(.largeTitle.bold())
            Text("\(app.bundleID) · \(app.version)").foregroundStyle(.secondary)
            HStack(spacing: 36) {
                Button("Launch", systemImage: "play.fill") { library.launch(app) }
                    .focused($launchFocused).disabled(library.busy)
                Button("Delete App", systemImage: "trash", role: .destructive) { pendingDeletion = app }.disabled(library.busy)
                Button("Close", systemImage: "xmark") { dismiss() }
            }
            Text("Press Play/Pause to launch. Inside a guest app, hold Play/Pause for two seconds to open the popup menu (customize it in Settings).")
                .font(.callout).foregroundStyle(.secondary).frame(maxWidth: 1000, alignment: .leading)
        }
        .padding(80).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear { launchFocused = true }
        .onPlayPauseCommand { library.launch(app) }
        .modifier(TVDeleteAppConfirmation(app: $pendingDeletion) { _ in dismiss() })
    }
}

private struct TVDeleteAppConfirmation: ViewModifier {
    @EnvironmentObject private var library: TVLibrary
    @Binding var app: TVGuest?
    var onDeleted: (TVGuest) -> Void = { _ in }

    func body(content: Content) -> some View {
        content.alert(app.map { "Delete \($0.name)?" } ?? "Delete app?", isPresented: Binding(
            get: { app != nil }, set: { if !$0 { app = nil } }), presenting: app) { guest in
            Button("Delete App and Data", role: .destructive) {
                if library.remove(guest) { onDeleted(guest) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("This removes the installed app and its local container.") }
    }
}

struct TVOperationStatus: View {
    @EnvironmentObject private var library: TVLibrary
    var body: some View {
        if !library.status.isEmpty {
            VStack(alignment: .leading, spacing: 24) {
                HStack(spacing: 24) {
                    if library.busy && !library.downloading { ProgressView() }
                    Text(library.status).font(.body).foregroundStyle(.secondary)
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if library.downloading { Button("Cancel Download") { library.cancelDownload() } }
                }
                if library.downloading {
                    TVDownloadProgressView(progress: library.downloadProgress)
                }
            }
        }
    }
}

/// The Install from… page: the three install sources stacked vertically in
/// one column — 1 QR Scan, 2 WebDAV, 3 URL — each in its own card.
struct TVInstallView: View {
    @EnvironmentObject private var library: TVLibrary
    @Binding var url: String
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Label("Install from…", systemImage: "arrow.down.circle").font(.title.bold())
                TVInstallSection(number: 1, title: "QR Scan", icon: "qrcode.viewfinder") {
                    TVDropzoneView()
                }
                TVInstallSection(number: 2, title: "WebDAV", icon: "server.rack") {
                    TVWebDAVView()
                }
                TVInstallSection(number: 3, title: "URL", icon: "link") {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("Enter a direct download link to a decrypted tvOS IPA, or a ZIP containing one IPA.")
                            .font(.callout).foregroundStyle(.secondary)
                        TextField("https://example.com/app.ipa", text: $url)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(library.busy)
                        Button("Download and Install", systemImage: "arrow.down.to.line") { library.install(url) }
                            .disabled(library.busy || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if !library.certificateInstalled {
                            Label("Import a signing certificate in Settings before installing apps.", systemImage: "key")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        TVOperationStatus()
                    }
                }
            }
            .padding(.horizontal, 64).padding(.vertical, 48)
            .frame(maxWidth: 1600, alignment: .leading)
        }
    }
}

private struct TVInstallSection<Content: View>: View {
    let number: Int
    let title: String
    let icon: String
    let content: Content

    init(number: Int, title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.number = number
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 16) {
                Text("\(number)")
                    .font(.headline.bold())
                    .frame(width: 44, height: 44)
                    .background(.blue.opacity(0.85), in: Circle())
                    .foregroundStyle(.white)
                Label(title, systemImage: icon).font(.title3.bold()).accessibilityAddTraits(.isHeader)
            }
            content
        }
        .padding(32)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .focusSection()
    }
}

struct TVSettingsView: View {
    @EnvironmentObject private var library: TVLibrary
    @EnvironmentObject private var receiver: TVReceiverModel
    @State private var certificateURL = ""
    @State private var password = ""
    @State private var confirmRemove = false
    // Popup menu (guest switcher dock) preferences. TVRemoteHooks reads the
    // same keys from the shared defaults when a guest starts, so changes
    // apply the next time a guest is entered.
    @AppStorage("tvPopup.edge") private var popupEdge = "right"
    @AppStorage("tvPopup.labelMode") private var popupLabelMode = "iconText"
    @AppStorage("tvPopup.iconSize") private var popupIconSize = "medium"
    @AppStorage("tvPopup.barWidth") private var popupBarWidth = "medium"
    @AppStorage("tvPopup.visibleCount") private var popupVisibleCount = 5
    @AppStorage("tvPopup.trigger") private var popupTrigger = "longPress"
    private var versionText: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String
        let build = info?["CFBundleVersion"] as? String
        switch (version, build) {
        case let (v?, b?) where !v.isEmpty && !b.isEmpty: return "Version \(v) (\(b))"
        case let (v?, _) where !v.isEmpty: return "Version \(v)"
        default: return "Version unknown"
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    Text("Settings").font(.largeTitle.bold())
                    TVSettingsGroup("SideTVStore TCP Server", icon: "network") {
                        TVReceiverSettings(receiver: receiver)
                    }
                    TVSettingsGroup("Signing Certificate", icon: "key") {
                        Label(library.certificateInstalled ? "Signing certificate installed" : "No signing certificate",
                              systemImage: library.certificateInstalled ? "checkmark.seal.fill" : "exclamationmark.circle")
                            .foregroundStyle(library.certificateInstalled ? .green : .orange)
                        Text("Enter a P12 download URL from the developer team that signed TVContainer. The certificate and password are stored in this Apple TV’s Keychain.")
                            .foregroundStyle(.secondary)
                        TextField("https://example.com/certificate.p12", text: $certificateURL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(library.busy)
                        SecureField("Certificate password (may be empty)", text: $password).disabled(library.busy)
                        HStack(spacing: 36) {
                            Button("Download Certificate", systemImage: "key.fill") {
                                library.importCertificate(certificateURL, password: password)
                                password = ""
                            }.disabled(library.busy || certificateURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if library.certificateInstalled {
                                Button("Remove Certificate", role: .destructive) { confirmRemove = true }.disabled(library.busy)
                            }
                        }
                        TVOperationStatus()
                    }
                    TVSettingsGroup("Popup Menu", icon: "dock.rectangle") {
                        Text("Inside a guest app, Play/Pause opens a floating dock along one edge of the screen to switch apps or return to TVContainer. Changes apply the next time you enter a guest.")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("Edge", selection: $popupEdge) {
                            Text("Left").tag("left")
                            Text("Right").tag("right")
                            Text("Top").tag("top")
                            Text("Bottom").tag("bottom")
                        }.pickerStyle(.segmented)
                        Picker("Show", selection: $popupLabelMode) {
                            Text("Icon only").tag("icon")
                            Text("Icon + name").tag("iconText")
                        }.pickerStyle(.segmented)
                        Picker("Icon size", selection: $popupIconSize) {
                            Text("Small").tag("small")
                            Text("Medium").tag("medium")
                            Text("Large").tag("large")
                        }.pickerStyle(.segmented)
                        Picker("Bar width", selection: $popupBarWidth) {
                            Text("Narrow").tag("narrow")
                            Text("Medium").tag("medium")
                            Text("Wide").tag("wide")
                        }.pickerStyle(.segmented)
                        Picker("Visible items", selection: $popupVisibleCount) {
                            ForEach(3...8, id: \.self) { count in
                                Text("\(count)").tag(count)
                            }
                        }.pickerStyle(.segmented)
                        Text("Items beyond the visible count scroll into view as you move focus along the dock.")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("Open with", selection: $popupTrigger) {
                            Text("Hold 2s").tag("longPress")
                            Text("Single press").tag("single")
                            Text("Both").tag("both")
                        }.pickerStyle(.segmented)
                        Text("Single press takes over the guest's own Play/Pause button (for example a video player's pause). Hold 2s leaves it to the guest.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    TVSettingsGroup("Local Storage", icon: "internaldrive") {
                        Text("tvOS may purge cached apps and guest data when storage is low. Keep your original IPAs and back up important guest data outside Apple TV.").foregroundStyle(.secondary)
                    }
                    TVSettingsGroup("About", icon: "info.circle") {
                        Text(versionText).foregroundStyle(.secondary)
                    }
                    Text("TVContainer · Standalone · tvOS 17+").font(.caption).foregroundStyle(.secondary)
                }.padding(80).frame(maxWidth: 1400, alignment: .leading)
            }
            .alert("Remove signing certificate?", isPresented: $confirmRemove) {
                Button("Remove", role: .destructive) { library.removeCertificate() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Import it again before installing or signing more apps.") }
        }
        .background(TVSettingsRemoteControl { receiver.fingerprintsHidden.toggle() }.frame(width: 0, height: 0))
    }
}

private struct TVSettingsGroup<Content: View>: View {
    let title: String
    let icon: String
    let content: Content

    init(_ title: String, icon: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.icon = icon
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Label(title, systemImage: icon).font(.title2.bold()).accessibilityAddTraits(.isHeader)
            content
        }
        .padding(36)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .focusSection()
    }
}

private struct TVSettingsRemoteControl: UIViewControllerRepresentable {
    let action: () -> Void
    func makeUIViewController(context: Context) -> Controller { Controller(action: action) }
    func updateUIViewController(_ controller: Controller, context: Context) { controller.action = action }
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.removeGesture() }

    final class Controller: UIViewController {
        var action: () -> Void
        private var gesture: UILongPressGestureRecognizer?
        init(action: @escaping () -> Void) { self.action = action; super.init(nibName: nil, bundle: nil) }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard gesture == nil, let window = view.window else { return }
            let gesture = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            gesture.allowedPressTypes = [NSNumber(value: UIPress.PressType.playPause.rawValue)]
            gesture.minimumPressDuration = 2
            gesture.cancelsTouchesInView = false
            window.addGestureRecognizer(gesture)
            self.gesture = gesture
        }
        override func viewWillDisappear(_ animated: Bool) { removeGesture(); super.viewWillDisappear(animated) }
        func removeGesture() {
            if let gesture { gesture.view?.removeGestureRecognizer(gesture) }
            gesture = nil
        }
        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began { action() }
        }
    }
}
