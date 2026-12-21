import SwiftUI

struct SplitVideosSheet: View {
    let album: GalleryAlbum
    @ObservedObject var manager: GalleryManager
    @Environment(\.dismiss) private var dismiss
    @State private var settings = SplitSettings.load()
    @State private var jobs: [SplitJob] = []
    @State private var progress: [String: SplitProgress] = [:]
    @State private var cachedCounts: [String: Int] = [:]
    @State private var scanning = true
    @State private var error: String?
    @State private var showingConfirmation = false
    @State private var runTask: Task<Void, Never>?

    private var completedCount: Int {
        progress.values.filter { if case .done = $0 { return true }; return false }.count
    }
    private var matchedJobs: [SplitJob] { jobs.filter { settings.matches($0.duration) } }
    private var totalBytes: Int64 { matchedJobs.reduce(0) { $0 + $1.bytes } }
    private var jobsHaveUnknownSize: Bool { matchedJobs.contains { $0.bytes <= 0 } }
    private var isRunning: Bool { runTask != nil }
    private var confirmationMessage: String {
        let action = album.filesystemAlbum == nil
            ? "Each original Photos item will move to Recently Deleted, removing it from every album, only after all chunks are verified in this album."
            : "Each original file will move to the Gallery Recycle Bin only after all chunks are verified in this folder."
        return "Verified chunks will be added to \(album.title). \(action)"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Split settings") {
                    HStack {
                        Text("Segment length (seconds)")
                        Spacer()
                        TextField("Seconds", value: $settings.seconds, format: .number)
                            .multilineTextAlignment(.trailing).frame(width: 90).keyboardType(.numberPad)
                    }
                    HStack {
                        Text("Maximum length (seconds)")
                        Spacer()
                        TextField("Seconds", value: $settings.maximum, format: .number)
                            .multilineTextAlignment(.trailing).frame(width: 90).keyboardType(.numberPad)
                    }
                    Stepper(value: $settings.workers, in: 1...4) {
                        LabeledContent("Parallel workers", value: "\(settings.workers)")
                    }
                    if settings.seconds > settings.maximum {
                        Label("Segment length must not exceed maximum length.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }.disabled(isRunning)

                if completedCount > 0 && !isRunning {
                    Label("Videos split successfully: \(completedCount)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Section("Long videos · \(matchedJobs.count)") {
                    if scanning {
                        ProgressView("Scanning \(album.title)…")
                    } else if matchedJobs.isEmpty {
                        ContentUnavailableView("No long videos", systemImage: "film", description: Text("Videos longer than \(durationLabel(Double(settings.maximum))) will appear here."))
                    } else {
                        LabeledContent("Total size", value: jobsHaveUnknownSize
                            ? "\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)) · some unknown"
                            : ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                        ForEach(matchedJobs) { job in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text(job.name).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(durationLabel(job.duration)).foregroundStyle(.secondary)
                                }
                                let cached = cachedCounts[job.id, default: 0]
                                if cached > 0 {
                                    Label("\(cached) verified chunk\(cached == 1 ? "" : "s") cached", systemImage: "arrow.clockwise.circle")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                progressView(for: job)
                            }
                        }
                    }
                }
                if let error {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }
            }
            .navigationTitle("Split Videos")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isRunning ? "Cancel" : "Close") {
                        if let runTask { runTask.cancel() } else { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Split \(matchedJobs.count)", systemImage: "film.stack") { showingConfirmation = true }
                        .disabled(scanning || matchedJobs.isEmpty || isRunning || settings.seconds > settings.maximum)
                }
            }
            .confirmationDialog("Split and replace the originals?", isPresented: $showingConfirmation, titleVisibility: .visible) {
                Button("Split Videos", role: .destructive) { startSplitting() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(confirmationMessage)
            }
            .task(id: settings.maximum) {
                guard !isRunning else { return }
                await scan()
            }
            .task(id: settings) {
                guard !isRunning, !scanning else { return }
                await updateCacheCounts()
            }
            .onChange(of: settings) { _, value in value.save() }
            .onChange(of: settings.seconds) { _, value in settings.seconds = min(300, max(1, value)) }
            .onChange(of: settings.maximum) { _, value in settings.maximum = min(86400, max(1, value)) }
            .onDisappear { runTask?.cancel() }
        }
        .frame(minWidth: 520, minHeight: 500)
    }

    @ViewBuilder private func progressView(for job: SplitJob) -> some View {
        switch progress[job.id] {
        case .working(_, 0): ProgressView("Preparing video…")
        case .working(let completed, let total):
            ProgressView(value: Double(completed), total: Double(max(total, 1))) {
                Text("Chunk \(completed) of \(total)")
            }
        case .publishing: ProgressView("Verifying and placing chunks…")
        case .done: Label("Complete", systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
        case .failed(let message): Label(message, systemImage: "xmark.circle.fill").foregroundStyle(.red).font(.caption)
        case .cancelled: Label("Cancelled · verified chunks kept for resume", systemImage: "pause.circle").foregroundStyle(.secondary).font(.caption)
        case nil: EmptyView()
        }
    }

    @MainActor private func scan() async {
        scanning = true
        error = nil
        do {
            let scannedJobs: [SplitJob]
            if let folder = album.filesystemAlbum {
                scannedJobs = try await SplitFolder.videos(albumID: folder.id)
            } else {
                scannedJobs = try await SplitPhotos.videos(albumID: album.id, maximum: settings.maximum)
            }
            try Task.checkCancellation()
            jobs = scannedJobs
            await updateCacheCounts()
            try Task.checkCancellation()
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
            jobs = []
        }
        scanning = false
    }

    private func updateCacheCounts() async {
        let snapshot = settings
        let visible = matchedJobs
        let counts = await Task.detached(priority: .utility) {
            Dictionary(uniqueKeysWithValues: visible.map { ($0.id, SplitPipeline.cachedCount($0, settings: snapshot)) })
        }.value
        guard !Task.isCancelled, settings == snapshot else { return }
        cachedCounts = counts
    }

    private func startSplitting() {
        settings.save()
        progress.removeAll()
        let candidates = matchedJobs
        runTask = Task {
            await SplitPipeline.run(candidates, settings: settings) { id, state in
                Task { @MainActor in progress[id] = state }
            }
            // Refresh even when the old task was cancelled after finishing earlier videos.
            scanning = true
            runTask = nil
            Task {
                if album.filesystemAlbum != nil { await manager.refreshFilesystemAlbum(album) }
                else { await manager.loadAlbums() }
                await scan()
            }
        }
    }

    private func durationLabel(_ value: Double) -> String {
        guard value.isFinite, value >= 0, value < Double(Int.max) else { return "—" }
        let seconds = Int(value.rounded())
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let remainder = seconds % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, remainder) : String(format: "%d:%02d", minutes, remainder)
    }
}
