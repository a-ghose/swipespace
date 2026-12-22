import AppKit
import AVKit
import SwiftUI

struct LargeFile: Identifiable, Sendable {
    let url: URL
    let size: Int64
    let modified: Date?
    let inode: UInt64?
    var id: URL { url }
}

struct ScanResult: Sendable {
    var files = [LargeFile]()
    var skipped = 0
}

struct FolderSuggestion: Identifiable, Sendable {
    let folder: URL
    let count: Int
    let bytes: Int64
    var id: URL { folder }
}

struct FolderSuggestions: Sendable {
    var folders = [FolderSuggestion]()
    var skippedFolders = 0
}

enum FileReview {
    static let minimum: Int64 = 50_000_000

    static func displaySize(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func reviewableFolder(_ chosen: URL) -> URL? {
        let root = chosen.resolvingSymlinksInPath().standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let protected = ["/System", "/Library", "/Applications", "/private", "/usr",
                         "/bin", "/sbin", "/dev", "/Volumes", home + "/Library", home + "/.Trash"]
        guard root.path != "/", root.path != home, root.path != "/Users",
              !protected.contains(where: { root.path == $0 || root.path.hasPrefix($0 + "/") }),
              !root.pathComponents.contains(where: { $0.hasPrefix(".") }) else { return nil }
        return root
    }

    static func suggestedFolders(_ candidates: [URL], excluding excludedPaths: Set<String>) -> FolderSuggestions {
        var result = FolderSuggestions()
        var visited = excludedPaths
        for candidate in candidates {
            if Task.isCancelled { break }
            guard let folder = reviewableFolder(candidate), visited.insert(folder.path).inserted else { continue }
            var count = 0
            var bytes: Int64 = 0
            let skipped = visitLargeFiles(in: folder) { _, size, _ in
                count += 1
                bytes += size
            }
            if Task.isCancelled { break }
            if skipped > 0 { result.skippedFolders += 1 }
            guard count > 0 else { continue }
            result.folders.append(FolderSuggestion(folder: folder, count: count, bytes: bytes))
        }
        result.folders.sort {
            $0.bytes == $1.bytes ? $0.folder.path < $1.folder.path : $0.bytes > $1.bytes
        }
        return result
    }

    static func scan(_ folder: URL) -> ScanResult {
        var result = ScanResult()
        let skipped = visitLargeFiles(in: folder) { url, size, modified in
            result.files.append(LargeFile(url: url, size: size, modified: modified, inode: inode(url)))
        }
        result.skipped = skipped
        result.files.sort {
            $0.size == $1.size ? $0.url.path < $1.url.path : $0.size > $1.size
        }
        return result
    }

    private static func visitLargeFiles(
        in folder: URL, visit: (URL, Int64, Date?) -> Void
    ) -> Int {
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
        ]
        var skipped = 0
        let paths = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in skipped += 1; return true }
        )
        guard let paths else { return 1 }
        for case let url as URL in paths {
            if Task.isCancelled { break }
            do {
                let values = try url.resourceValues(forKeys: keys)
                guard values.isRegularFile == true, values.isSymbolicLink != true,
                      let size = values.fileSize, Int64(size) >= minimum else { continue }
                visit(url, Int64(size), values.contentModificationDate)
            } catch {
                skipped += 1
            }
        }
        return skipped
    }

    static func inode(_ url: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber]
            as? NSNumber)?.uint64Value
    }

    static func trash(_ file: LargeFile, in root: URL) throws -> URL? {
        let url = URL(fileURLWithPath: file.url.path)
        let values = try url.resourceValues(forKeys: [
            .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey
        ])
        guard url.resolvingSymlinksInPath().path == url.path,
              url.path.hasPrefix(root.path + "/"),
              values.isRegularFile == true, values.isSymbolicLink != true,
              values.fileSize.map(Int64.init) == file.size,
              values.contentModificationDate == file.modified,
              let inode = file.inode, self.inode(url) == inode else {
            throw NSError(domain: "SwipeSpace", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "This file changed after the scan. Rescan the folder to review it again."
            ])
        }
        var destination: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &destination)
        return destination as URL?
    }
}

@main
struct SwipeSpaceApp: App {
    var body: some Scene {
        Window("SwipeSpace", id: "review") {
            ReviewView()
                .frame(minWidth: 660, minHeight: 690)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 740, height: 760)
        .windowResizability(.contentMinSize)
    }
}

struct ReviewView: View {
    @State private var folder: URL?
    @State private var files = [LargeFile]()
    @State private var index = 0
    @State private var skipped = 0
    @State private var trashedBytes: Int64 = 0
    @State private var scanTask: Task<ScanResult, Never>?
    @State private var scanID = UUID()
    @State private var scanning = false
    @State private var drag: CGFloat = 0
    @State private var error: String?
    @State private var undo: (file: LargeFile, destination: URL)?
    @State private var preview: LargeFile?
    @State private var showingSuggestions = false
    @State private var reviewedFolders = Set<String>()

    private let mint = Color(red: 0.47, green: 0.93, blue: 0.72)
    private let rose = Color(red: 1, green: 0.53, blue: 0.56)
    private let ink = Color(red: 0.047, green: 0.067, blue: 0.095)
    private var current: LargeFile? { files.indices.contains(index) ? files[index] : nil }

    var body: some View {
        VStack(spacing: 22) {
            header
            if let folder { progress(folder) }
            Spacer(minLength: 0)
            if scanning {
                VStack(spacing: 16) {
                    ProgressView().controlSize(.large)
                    Text("Finding large files…").font(.title3)
                    Button("Cancel scan", action: cancelScan)
                }
                .frame(maxHeight: .infinity)
            } else if let file = current {
                deck(file)
                actions(file)
            } else {
                empty
            }
            Spacer(minLength: 0)
            footer
        }
        .padding(30)
        .background {
            ZStack {
                ink
                RadialGradient(colors: [mint.opacity(0.13), .clear], center: .topTrailing,
                               startRadius: 0, endRadius: 570)
            }
            .ignoresSafeArea()
        }
        .alert("File review", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
        .sheet(item: $preview) { file in
            VideoPreview(file: file)
        }
        .sheet(isPresented: $showingSuggestions) {
            SuggestedFoldersView(excludedPaths: foldersToSkip) { suggested in
                showingSuggestions = false
                scan(suggested)
            }
        }
    }

    private var foldersToSkip: Set<String> {
        guard let folder else { return reviewedFolders }
        return reviewedFolders.union([folder.path])
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.stack.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 42, height: 42)
                .background(mint, in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 2) {
                Text("SwipeSpace").font(.system(size: 24, weight: .bold, design: .rounded))
                Text("Large file review").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                showingSuggestions = true
            } label: {
                Label("Suggested folders", systemImage: "chart.bar")
            }
            .buttonStyle(.bordered).controlSize(.large)
            .disabled(scanning)
            Button(action: chooseFolder) {
                Label("Choose folder", systemImage: "folder")
            }
            .buttonStyle(.bordered).controlSize(.large)
        }
    }

    private func progress(_ folder: URL) -> some View {
        VStack(spacing: 8) {
            HStack {
                Label(folder.lastPathComponent, systemImage: "folder").help(folder.path)
                Spacer()
                Text(scanning ? "Scanning" : "\(index) of \(files.count) reviewed")
                    .monospacedDigit()
                Button {
                    scan(folder)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Rescan folder")
                .disabled(scanning)
            }
            .font(.callout)
            .foregroundStyle(.secondary)
            ProgressView(value: Double(index), total: Double(max(files.count, 1)))
                .tint(mint)
        }
    }

    private func deck(_ file: LargeFile) -> some View {
        ZStack {
            if index + 1 < files.count {
                RoundedRectangle(cornerRadius: 26)
                    .fill(.white.opacity(0.06))
                    .frame(width: 510, height: 327)
                    .offset(y: 12)
            }
            VStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path))
                    .resizable().scaledToFit()
                    .frame(width: 78, height: 78)
                    .accessibilityHidden(true)
                Text(FileReview.displaySize(file.size))
                    .font(.system(size: 55, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(mint)
                Text(file.url.lastPathComponent)
                    .font(.title3.weight(.semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                Text(file.url.deletingLastPathComponent().path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let modified = file.modified {
                    Text("Modified \(modified.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if file.url.pathExtension.lowercased() == "mov" {
                    Button {
                        preview = file
                    } label: {
                        Label("Preview video", systemImage: "play.circle")
                    }
                    .buttonStyle(.bordered)
                    .tint(mint)
                }
            }
            .padding(.horizontal, 32)
            .frame(width: 540, height: 330)
            .background {
                RoundedRectangle(cornerRadius: 26)
                    .fill(LinearGradient(colors: [Color(red: 0.13, green: 0.19, blue: 0.24),
                                                  Color(red: 0.08, green: 0.11, blue: 0.16)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .strokeBorder(.white.opacity(0.15), lineWidth: 1)
                    .shadow(color: .black.opacity(0.35), radius: 20, y: 10)
            }
            .overlay(alignment: drag < 0 ? .topTrailing : .topLeading) {
                if abs(drag) > 25 {
                    Text(drag < 0 ? "TRASH" : "KEEP")
                        .font(.caption.bold()).tracking(2)
                        .foregroundStyle(drag < 0 ? rose : mint)
                        .padding(9)
                        .background(ink, in: Capsule())
                        .padding(20)
                        .accessibilityHidden(true)
                }
            }
            .rotationEffect(.degrees(Double(drag) / 25))
            .offset(x: drag)
            .gesture(DragGesture(minimumDistance: 14)
                .onChanged { drag = max(-220, min(220, $0.translation.width)) }
                .onEnded { value in
                    let width = value.translation.width
                    withAnimation(.spring(response: 0.28)) { drag = 0 }
                    if width > 115 { keep(file) }
                    if width < -115 { trash(file) }
                })
        }
        .padding(.bottom, 10)
        .accessibilityElement(children: .combine)
    }

    private func actions(_ file: LargeFile) -> some View {
        HStack(spacing: 14) {
            Button { trash(file) } label: {
                Label("Move to Trash", systemImage: "trash")
                    .frame(width: 132)
            }
            .tint(rose).keyboardShortcut(.leftArrow, modifiers: [.command])
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            } label: {
                Label("Show in Finder", systemImage: "magnifyingglass")
                    .frame(width: 125)
            }
            Button { keep(file) } label: {
                Label("Keep", systemImage: "checkmark")
                    .frame(width: 105)
            }
            .tint(mint).keyboardShortcut(.rightArrow, modifiers: [.command])
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private var empty: some View {
        VStack(spacing: 17) {
            Image(systemName: folder == nil ? "folder" : "checkmark.circle")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(mint)
            Text(folder == nil ? "Make room for what matters" :
                    (files.isEmpty ? "No large files found" : "Folder reviewed"))
                .font(.system(size: 33, weight: .bold, design: .rounded))
            Text(folder == nil ? "Pick a folder and review files over 50 MB, largest first." :
                    (files.isEmpty ? "This scan found no eligible files of 50 MB or more." :
                                    "Review another folder or rescan this one anytime."))
                .foregroundStyle(.secondary)
            if folder == nil {
                Button("Review Downloads") {
                    chooseFolder(startingIn: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first)
                }
                .tint(mint).buttonStyle(.borderedProminent).controlSize(.large)
            } else {
                Button("Find the next folder") { showingSuggestions = true }
                    .tint(mint).buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            HStack {
                Label("\(FileReview.displaySize(trashedBytes)) moved to Trash", systemImage: "trash")
                Spacer()
                if undo != nil {
                    Button("Undo last move", action: restore)
                        .keyboardShortcut("z", modifiers: [.command])
                }
            }
            Text(skipped > 0 ? "\(skipped) scan errors. Check folder permissions." :
                    "Drag left to trash or right to keep. Review Trash in Finder to reclaim space.")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
    }

    private func chooseFolder() { chooseFolder(startingIn: folder) }

    private func chooseFolder(startingIn: URL?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = startingIn
        panel.prompt = "Review Folder"
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        scan(chosen)
    }

    private func scan(_ chosen: URL) {
        guard let root = FileReview.reviewableFolder(chosen) else {
            error = "Choose a personal folder such as Downloads, Desktop, or Documents."
            return
        }
        cancelScan()
        let id = UUID()
        scanID = id
        folder = root
        files = []
        index = 0
        skipped = 0
        scanning = true
        let task = Task.detached(priority: .userInitiated) { FileReview.scan(root) }
        scanTask = task
        Task { @MainActor in
            let result = await task.value
            guard scanID == id else { return }
            files = result.files
            skipped = result.skipped
            scanning = false
            scanTask = nil
        }
    }

    private func cancelScan() {
        guard let scanTask else { return }
        scanTask.cancel()
        scanID = UUID()
        self.scanTask = nil
        scanning = false
        folder = nil
    }

    private func keep(_ file: LargeFile) {
        guard current?.id == file.id else { return }
        advance()
    }

    private func trash(_ file: LargeFile) {
        guard let folder, current?.id == file.id else { return }
        do {
            let destination = try FileReview.trash(file, in: folder)
            undo = destination.map { (file, $0) }
            trashedBytes += file.size
            advance()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func advance() {
        index += 1
        if index == files.count, let folder { reviewedFolders.insert(folder.path) }
    }

    private func restore() {
        guard let undo else { return }
        let original = undo.file.url
        let parent = original.deletingLastPathComponent()
        do {
            guard parent.resolvingSymlinksInPath().path == parent.path,
                  FileReview.inode(undo.destination) == undo.file.inode else {
                error = "The original folder or Trash item changed. Check the file in Finder."
                return
            }
            try FileManager.default.moveItem(at: undo.destination, to: original)
            trashedBytes -= undo.file.size
            self.undo = nil
            reviewedFolders = reviewedFolders.filter { !original.path.hasPrefix($0 + "/") }
            if !scanning, let folder, original.path.hasPrefix(folder.path + "/") {
                if let previous = files.firstIndex(where: { $0.id == original }) {
                    if previous < index {
                        files.remove(at: previous)
                        index -= 1
                        files.insert(undo.file, at: index)
                    }
                } else {
                    files.insert(undo.file, at: index)
                }
            }
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct SuggestedFoldersView: View {
    let excludedPaths: Set<String>
    let onSelect: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var suggestions: FolderSuggestions?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Suggested folders").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Ranks Downloads, Desktop, Documents, Movies, Pictures, and Music by the combined size of files at least 50 MB. Skips folders reviewed in this session.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let suggestions {
                if suggestions.folders.isEmpty {
                    ContentUnavailableView("No large files found", systemImage: "folder",
                                           description: Text("Choose another folder to review its files."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(suggestions.folders) { suggestion in
                        HStack(spacing: 12) {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.mint)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(suggestion.folder.lastPathComponent).font(.headline)
                                Text("\(suggestion.count) large \(suggestion.count == 1 ? "file" : "files")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(FileReview.displaySize(suggestion.bytes)).monospacedDigit()
                            Button("Review") { onSelect(suggestion.folder) }
                                .accessibilityLabel("Review \(suggestion.folder.lastPathComponent)")
                        }
                        .padding(.vertical, 5)
                    }
                    .listStyle(.plain)
                }
                if suggestions.skippedFolders > 0 {
                    Text("Some files couldn’t be read. Results may be incomplete.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                ProgressView("Checking folders…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Text("Actual space recovered can vary. Files still go to Finder Trash first.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(22)
        .frame(width: 580, height: 420)
        .task {
            let directories: [FileManager.SearchPathDirectory] = [
                .downloadsDirectory, .desktopDirectory, .documentDirectory,
                .moviesDirectory, .picturesDirectory, .musicDirectory
            ]
            let candidates = directories.compactMap {
                FileManager.default.urls(for: $0, in: .userDomainMask).first
            }
            let scan = Task.detached(priority: .userInitiated) {
                FileReview.suggestedFolders(candidates, excluding: excludedPaths)
            }
            let results = await withTaskCancellationHandler {
                await scan.value
            } onCancel: {
                scan.cancel()
            }
            if !Task.isCancelled { suggestions = results }
        }
    }
}

struct VideoPreview: View {
    let file: LargeFile
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var playbackError: String?

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 16) {
                Label(file.url.lastPathComponent, systemImage: "film")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 12).fill(.black)
                if let player {
                    NativeVideoPlayer(player: player)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                } else if let playbackError {
                    VStack(spacing: 10) {
                        Label("Video couldn’t play", systemImage: "exclamationmark.circle")
                            .font(.headline)
                        Text(playbackError).multilineTextAlignment(.center)
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([file.url])
                        }
                    }
                    .padding(24)
                } else {
                    ProgressView("Loading video…")
                }
            }
        }
        .padding(20)
        .frame(width: 620, height: 420)
        .task {
            let asset = AVURLAsset(url: file.url)
            do {
                guard try await asset.load(.isPlayable) else {
                    playbackError = "This file uses a format that macOS can’t play."
                    return
                }
                guard !Task.isCancelled else { return }
                player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            } catch {
                guard !Task.isCancelled else { return }
                playbackError = error.localizedDescription
            }
        }
        .onDisappear { player?.pause() }
    }
}

// Use AVPlayerView directly for compatibility with macOS Sonoma.
private struct NativeVideoPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.player = player
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player {
            view.player = player
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
