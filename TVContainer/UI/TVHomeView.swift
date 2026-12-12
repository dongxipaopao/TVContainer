import SwiftUI
import UIKit

struct TVHomeView: View {
    @EnvironmentObject private var library: TVLibrary
    @State private var selectedTab = 0
    @State private var installURL = ""
    var body: some View {
        TabView(selection: $selectedTab) {
            TVAppsView().tabItem { Label("应用", systemImage: "square.grid.2x2") }.tag(0)
            TVInstallView(url: $installURL).tabItem { Label("安装", systemImage: "arrow.down.circle") }.tag(1)
            TVSettingsView().tabItem { Label("设置", systemImage: "gearshape") }.tag(2)
#if DEBUG
            TVCrashLogsView().tabItem { Label("日志", systemImage: "doc.text.magnifyingglass") }.tag(4)
#endif
        }
        .overlay {
            if let name = library.launchingName {
                ZStack {
                    Color.black.ignoresSafeArea()
                    VStack(spacing: 28) {
                        ProgressView().controlSize(.large)
                        Text(name).font(.title2.bold())
                    }
                }
                .transition(.opacity)
            }
        }
        .animation(nil, value: library.launchingName)
        .alert("TVContainer", isPresented: Binding(get: { library.error != nil }, set: { if !$0 { library.error = nil } })) {
            Button("确定") { library.error = nil }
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
                    result.append(.folder(id: item.id, name: item.name ?? "文件夹", appIDs: members))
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
            next[targetIndex] = .folder(id: target.id, name: target.name ?? "文件夹", appIDs: members)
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
            replacement = [.folder(id: folderID, name: items[index].name ?? "文件夹", appIDs: members), .app(appID)]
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
                    result.append(.folder(id: item.id, name: item.name ?? "文件夹", appIDs: members))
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
        if !existing.contains("文件夹") { return "文件夹" }
        var number = 2
        while existing.contains("文件夹 \(number)") { number += 1 }
        return "文件夹 \(number)"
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
    @State private var isVisible = false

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
            return "编辑主屏 — 选中一个应用拿起它 · 按菜单键完成"
        }
        if let candidateID = stackCandidateID,
           let candidate = layout.items.first(where: { $0.id == candidateID }) {
            return candidate.isFolder
                ? "按确认加入文件夹 · 再按一次同方向交换位置"
                : "按确认创建文件夹 · 再按一次同方向交换位置"
        }
        return "用遥控器移动 · 再按确认放下 · 按菜单键完成"
    }

    private var rowStarts: [Int] {
        Array(stride(from: 0, to: layout.items.count, by: TVHomeTileMetrics.columns))
    }

    var body: some View {
        ZStack {
            backdrop
            if library.apps.isEmpty {
                VStack(spacing: 24) {
                    Image(systemName: "appletv").font(.system(size: 90))
                    Text("为你的应用腾个位置").font(.title2.bold())
                    Text("先在「设置」里导入签名证书，再到「安装」页安装应用。")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                ScrollView {
                    // Eager rows, not LazyVGrid: lazy rows below the fold are
                    // never materialised, leaving the focus engine no tile to
                    // move down to, so the grid cannot scroll. Guest counts
                    // are small enough to build every tile up front.
                    VStack(alignment: .leading, spacing: TVHomeTileMetrics.rowSpacing) {
                        ForEach(rowStarts, id: \.self) { rowStart in
                            HStack(alignment: .top, spacing: TVHomeTileMetrics.columnSpacing) {
                                ForEach(rowStart..<min(rowStart + TVHomeTileMetrics.columns,
                                                       layout.items.count), id: \.self) { index in
                                    tile(layout.items[index], index: index)
                                }
                                if layout.items.count - rowStart < TVHomeTileMetrics.columns {
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // 4×400 tiles + 3×40 spacing = 1720; 60pt sides keep
                    // the row inside the 1920pt screen with room for the
                    // focus lift. The top inset keeps the first row fully
                    // below the floating tab bar.
                    .padding(.horizontal, 60)
                    .padding(.top, 190)
                    .padding(.bottom, 96)
                }
                .scrollBounceBehavior(.basedOnSize)
                .disabled(openFolderID != nil || renamingFolderID != nil || detailFolderID != nil)
                .onChange(of: focusedID) { _, newID in
                    guard let newID,
                          let index = layout.items.firstIndex(where: { $0.id == newID }) else { return }
                    withAnimation(.easeInOut(duration: 0.3)) {
                        // First row: keep it under the tab bar instead of
                        // scrolling it to the very top edge.
                        proxy.scrollTo(newID, anchor: index < TVHomeTileMetrics.columns
                                       ? UnitPoint(x: 0.5, y: 0.32) : .center)
                    }
                }
                }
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
        .onAppear {
            isVisible = true
            // First frame first: the guest scan/icon load runs after
            // this dark frame is on screen, shortening the tvOS home
            // flash when returning from a guest (see TVLibrary.init).
            // onChange(of: library.apps) reconciles layout + focus.
            if library.apps.isEmpty {
                DispatchQueue.main.async { library.reload() }
            }
            layout.reconcile(apps: library.apps)
            // Land focus on a tile deterministically. defaultFocus lost
            // the race with the TabView's tab bar on device, leaving
            // focus stranded in the bar with no way down into the grid.
            if focusedID == nil || !layout.items.contains(where: { $0.id == focusedID }) {
                focusedID = layout.items.first?.id
            }
        }
        .onDisappear { isVisible = false }
        .onChange(of: library.apps.map(\.id)) { _, _ in
            layout.reconcile(apps: library.apps)
            if openFolderID != nil, openFolder == nil { openFolderID = nil }
            if let focusedID, !layout.items.contains(where: { $0.id == focusedID }) {
                self.focusedID = layout.items.first?.id
            } else if focusedID == nil, isVisible {
                focusedID = layout.items.first?.id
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
        .modifier(TVHomeCommands(editing: editing,
                                 carrying: carriedID != nil,
                                 overlayOpen: openFolderID != nil || renamingFolderID != nil || detailFolderID != nil,
                                 move: handleMoveCommand,
                                 exit: handleExit))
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
                    TVFolderCard(name: item.name ?? "文件夹",
                                 apps: (item.appIDs ?? []).compactMap { appByID[$0] },
                                 showName: focusedID == item.id || carriedID == item.id,
                                 focused: focusedID == item.id,
                                 rotation: jiggleRotation(item: item, index: index),
                                 lifted: carriedID == item.id,
                                 stackTarget: stackCandidateID == item.id)
                } else if let app = appByID[item.id] {
                    TVGuestCard(app: app,
                                showName: focusedID == item.id || carriedID == item.id,
                                focused: focusedID == item.id,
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
        // TVTileButtonStyle renders the label verbatim. Neither .card
        // (material plate) nor .plain (tvOS still draws a pale focused
        // highlight plate behind artwork + name; focusEffectDisabled
        // does not remove a style's own focused background — that is
        // why the white frame survived 1.0.23) may be used here. Like
        // the tvOS Home Screen, focus is just the artwork scaling up
        // with the name appearing underneath, no frame or plate.
        .buttonStyle(TVTileButtonStyle())
        .focusEffectDisabled(true)
        .focused($focusedID, equals: item.id)
        .id(item.id)
        .disabled(library.busy || library.launchingName != nil)
        .contextMenu { tileMenu(item) }
    }

    @ViewBuilder
    private func tileMenu(_ item: TVHomeItem) -> some View {
        if editing {
            Button("完成编辑", systemImage: "checkmark") { endEditing() }
            if item.isFolder {
                Button("重命名文件夹", systemImage: "pencil") { beginRename(item) }
                Button("解散文件夹", systemImage: "rectangle.stack.badge.minus") {
                    layout.dissolveFolder(item.id)
                }
            }
        } else {
            Button("编辑主屏", systemImage: "square.and.pencil") { startEditing(item) }
            if item.isFolder {
                Button("打开文件夹", systemImage: "folder") { open(item) }
                Button("重命名文件夹", systemImage: "pencil") { beginRename(item) }
                Button("解散文件夹", systemImage: "rectangle.stack.badge.minus") {
                    layout.dissolveFolder(item.id)
                }
                Button("文件夹信息", systemImage: "exclamationmark.circle") { detailFolderID = item.id }
            } else if let app = appByID[item.id] {
                Button("启动", systemImage: "play.fill") { library.launch(app) }
                    .disabled(library.busy)
                Button("卸载", systemImage: "trash", role: .destructive) { pendingDeletion = app }
                    .disabled(library.busy)
                Button("App 信息", systemImage: "exclamationmark.circle") { detailApp = app }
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
                    Text(folder.name ?? "文件夹").font(.title.bold())
                    Spacer()
                    Button("重命名", systemImage: "pencil") { beginRename(folder) }
                    Button("关闭", systemImage: "xmark") { openFolderID = nil }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: TVHomeTileMetrics.rowSpacing) {
                        ForEach(Array(stride(from: 0, to: apps.count, by: 3)), id: \.self) { rowStart in
                          HStack(alignment: .top, spacing: TVHomeTileMetrics.columnSpacing) {
                            ForEach(Array(apps[rowStart..<min(rowStart + 3, apps.count)])) { app in
                            Button { library.launch(app) } label: {
                                TVGuestCard(app: app, showName: folderFocusedID == app.id,
                                            focused: folderFocusedID == app.id)
                            }
                            .buttonStyle(TVTileButtonStyle())
                            .focusEffectDisabled(true)
                            .focused($folderFocusedID, equals: app.id)
                            .disabled(library.busy || library.launchingName != nil)
                            .contextMenu {
                                Button("编辑主屏", systemImage: "square.and.pencil") {
                                    openFolderID = nil
                                    startEditing(folder)
                                }
                                Button("移出文件夹", systemImage: "rectangle.portrait.and.arrow.right") {
                                    layout.moveOut(appID: app.id, from: folder.id)
                                    if openFolder == nil {
                                        openFolderID = nil
                                        focusedID = app.id
                                    }
                                }
                                Button("启动", systemImage: "play.fill") { library.launch(app) }
                                    .disabled(library.busy)
                                Button("卸载", systemImage: "trash", role: .destructive) {
                                    pendingDeletion = app
                                }
                                .disabled(library.busy)
                                Button("App 信息", systemImage: "exclamationmark.circle") { detailApp = app }
                            }
                            }
                            if apps.count - rowStart < 3 { Spacer(minLength: 0) }
                          }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                Label(folder.name ?? "文件夹", systemImage: "folder").font(.title.bold())
                Text("\(apps.count) 个应用").foregroundStyle(.secondary)
                ForEach(apps) { app in
                    Text("\(app.name) · \(app.version)").font(.headline)
                }
                HStack(spacing: 36) {
                    Button("打开文件夹", systemImage: "folder") {
                        detailFolderID = nil
                        open(folder)
                    }
                    Button("重命名文件夹", systemImage: "pencil") {
                        detailFolderID = nil
                        beginRename(folder)
                    }
                    Button("关闭", systemImage: "xmark") { detailFolderID = nil }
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
                Text("重命名文件夹").font(.title2.bold())
                TextField("文件夹名称", text: $renameText)
                    .focused($renameFocused)
                HStack(spacing: 36) {
                    Button("保存") {
                        if let renamingFolderID {
                            layout.renameFolder(renamingFolderID, to: renameText)
                        }
                        renamingFolderID = nil
                    }
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button("取消", role: .cancel) { renamingFolderID = nil }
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
    /// Directional presses are handled manually instead of trusting the
    /// focus engine's geometry search, which on device could not travel
    /// between the floating tab bar and the grid (focus stayed stranded
    /// at the top). Moving up from the first row releases focus to the
    /// tab bar; the grid is entered again by moving down from the bar,
    /// which the geometry (first row fully below the bar, no focus
    /// section trapping movement) now allows.
    private func handleMoveCommand(_ direction: MoveCommandDirection) {
        if editing, carriedID != nil {
            handleMove(direction)
        } else {
            moveFocus(direction)
        }
    }

    private func moveFocus(_ direction: MoveCommandDirection) {
        guard let focusedID,
              let index = layout.items.firstIndex(where: { $0.id == focusedID }) else {
            self.focusedID = layout.items.first?.id
            return
        }
        let columns = TVHomeTileMetrics.columns
        let count = layout.items.count
        let target: Int?
        switch direction {
        case .left: target = index > 0 ? index - 1 : nil
        case .right: target = index + 1 < count ? index + 1 : nil
        case .up:
            if index < columns {
                self.focusedID = nil
                return
            }
            target = index - columns
        case .down:
            if index + columns < count {
                target = index + columns
            } else if index / columns < (count - 1) / columns {
                target = count - 1
            } else {
                target = nil
            }
        @unknown default: target = nil
        }
        if let target, layout.items.indices.contains(target) {
            self.focusedID = layout.items[target].id
        }
    }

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
        renameText = folder.name ?? "文件夹"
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

/// Directional presses on the grid are always handled manually (see
/// handleMoveCommand) — the focus engine's geometry search stranded
/// focus at the top of the Apps page on device. While an overlay is
/// open the handler is removed so the system moves focus inside the
/// overlay. Exit is handled only in edit mode or with an overlay open.
/// Handlers are never installed with a nil closure: on tvOS that still
/// intercepts the remote's presses.
private struct TVHomeCommands: ViewModifier {
    let editing: Bool
    let carrying: Bool
    let overlayOpen: Bool
    let move: (MoveCommandDirection) -> Void
    let exit: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if overlayOpen {
            content.onExitCommand(perform: exit)
        } else if editing {
            content
                .onMoveCommand(perform: move)
                .onExitCommand(perform: exit)
        } else {
            content.onMoveCommand(perform: move)
        }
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
                Button("启动", systemImage: "play.fill") { library.launch(app) }
                    .focused($launchFocused).disabled(library.busy)
                Button("卸载", systemImage: "trash", role: .destructive) { pendingDeletion = app }.disabled(library.busy)
                Button("关闭", systemImage: "xmark") { dismiss() }
            }
            Text("按播放/暂停键启动。在应用内长按播放/暂停键两秒打开弹出菜单（可在「设置」里自定义）。")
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
        content.alert(app.map { "卸载「\($0.name)」？" } ?? "卸载应用？", isPresented: Binding(
            get: { app != nil }, set: { if !$0 { app = nil } }), presenting: app) { guest in
            Button("卸载应用和数据", role: .destructive) {
                if library.remove(guest) { onDeleted(guest) }
            }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("将删除已安装的应用及其本地数据。") }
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
                    if library.downloading { Button("取消下载") { library.cancelDownload() } }
                }
                if library.downloading {
                    TVDownloadProgressView(progress: library.downloadProgress)
                }
            }
        }
    }
}

/// The Install page: the three install sources stacked vertically in
/// one column — 1 QR Scan, 2 WebDAV, 3 URL — each in its own card.
struct TVInstallView: View {
    @EnvironmentObject private var library: TVLibrary
    @Binding var url: String
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Label("安装", systemImage: "arrow.down.circle").font(.title.bold())
                TVInstallSection(number: 1, title: "扫码安装", icon: "qrcode.viewfinder") {
                    TVDropzoneView()
                }
                TVInstallSection(number: 2, title: "WebDAV", icon: "server.rack") {
                    TVWebDAVView()
                }
                TVInstallSection(number: 3, title: "URL", icon: "link") {
                    VStack(alignment: .leading, spacing: 20) {
                        Text("输入已解密 tvOS IPA 的直链，或包含一个 IPA 的 ZIP 链接。")
                            .font(.callout).foregroundStyle(.secondary)
                        TextField("https://example.com/app.ipa", text: $url)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(library.busy)
                        Button("下载并安装", systemImage: "arrow.down.to.line") { library.install(url) }
                            .disabled(library.busy || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if !library.certificateInstalled {
                            Label("安装应用前请先在「设置」里导入签名证书。", systemImage: "key")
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
        case let (v?, b?) where !v.isEmpty && !b.isEmpty: return "版本 \(v) (\(b))"
        case let (v?, _) where !v.isEmpty: return "版本 \(v)"
        default: return "版本未知"
        }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 36) {
                    Text("设置").font(.largeTitle.bold())
                    TVSettingsGroup("SideTVStore 服务器", icon: "network") {
                        TVReceiverSettings(receiver: receiver)
                    }
                    TVSettingsGroup("签名证书", icon: "key") {
                        Label(library.certificateInstalled ? "签名证书已安装" : "未安装签名证书",
                              systemImage: library.certificateInstalled ? "checkmark.seal.fill" : "exclamationmark.circle")
                            .foregroundStyle(library.certificateInstalled ? .green : .orange)
                        Text("输入与 TVContainer 签名团队一致的 P12 证书下载链接。证书和密码保存在这台 Apple TV 的钥匙串中。")
                            .foregroundStyle(.secondary)
                        TextField("https://example.com/certificate.p12", text: $certificateURL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(library.busy)
                        SecureField("证书密码（可为空）", text: $password).disabled(library.busy)
                        HStack(spacing: 36) {
                            Button("下载证书", systemImage: "key.fill") {
                                library.importCertificate(certificateURL, password: password)
                                password = ""
                            }.disabled(library.busy || certificateURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            if library.certificateInstalled {
                                Button("移除证书", role: .destructive) { confirmRemove = true }.disabled(library.busy)
                            }
                        }
                        TVOperationStatus()
                    }
                    TVSettingsGroup("弹出菜单", icon: "dock.rectangle") {
                        Text("在应用内按播放/暂停键，沿屏幕一侧弹出悬浮菜单，可切换应用或返回 TVContainer。修改后下次进入应用生效。")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("贴边位置", selection: $popupEdge) {
                            Text("左").tag("left")
                            Text("右").tag("right")
                            Text("上").tag("top")
                            Text("下").tag("bottom")
                        }.pickerStyle(.segmented)
                        Picker("显示方式", selection: $popupLabelMode) {
                            Text("仅图标").tag("icon")
                            Text("图标+文字").tag("iconText")
                        }.pickerStyle(.segmented)
                        Picker("图标大小", selection: $popupIconSize) {
                            Text("小").tag("small")
                            Text("中").tag("medium")
                            Text("大").tag("large")
                        }.pickerStyle(.segmented)
                        Picker("菜单宽度", selection: $popupBarWidth) {
                            Text("窄").tag("narrow")
                            Text("中").tag("medium")
                            Text("宽").tag("wide")
                        }.pickerStyle(.segmented)
                        Picker("展示个数", selection: $popupVisibleCount) {
                            ForEach(3...8, id: \.self) { count in
                                Text("\(count)").tag(count)
                            }
                        }.pickerStyle(.segmented)
                        Text("超出展示个数的项目，移动焦点时可滑动查看。")
                            .font(.callout).foregroundStyle(.secondary)
                        Picker("触发方式", selection: $popupTrigger) {
                            Text("长按 2 秒").tag("longPress")
                            Text("单击").tag("single")
                            Text("两者").tag("both")
                        }.pickerStyle(.segmented)
                        Text("单击会占用应用自身的播放/暂停键（例如视频播放器的暂停）。长按 2 秒则不影响应用。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    TVSettingsGroup("本地存储", icon: "internaldrive") {
                        Text("存储空间不足时，tvOS 可能清理缓存的应用和数据。请保留原始 IPA，并把重要数据备份到 Apple TV 之外。").foregroundStyle(.secondary)
                    }
                    TVSettingsGroup("关于", icon: "info.circle") {
                        Text(versionText).foregroundStyle(.secondary)
                        // Last relaunch diagnostic (exec/spawn errno): a
                        // screenshot of this line tells why switching
                        // still flashes the tvOS home screen.
                        let diag = TVRelaunchDiagnostic() ?? ""
                        Text(diag.isEmpty ? "切换诊断：暂无记录" : "切换诊断：\(diag)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("TVContainer · Standalone · tvOS 17+").font(.caption).foregroundStyle(.secondary)
                }.padding(80).frame(maxWidth: 1400, alignment: .leading)
            }
            .alert("移除签名证书？", isPresented: $confirmRemove) {
                Button("移除", role: .destructive) { library.removeCertificate() }
                Button("取消", role: .cancel) {}
            } message: { Text("再次安装或签名应用前需要重新导入。") }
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
