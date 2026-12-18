#if os(visionOS)
import SwiftUI

struct GalleryFilesystemInfoButton: View {
    let record: GalleryFilesystemMediaRecord
    @State private var showingInfo = false

    var body: some View {
        Button("Info", systemImage: "info.circle") { showingInfo = true }
            .sheet(isPresented: $showingInfo) { GalleryFilesystemInfoView(record: record) }
    }
}

struct GalleryFilesystemInfoView: View {
    let record: GalleryFilesystemMediaRecord
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name", value: record.filename)
                    LabeledContent("Kind", value: kind)
                    LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: record.fileSize, countStyle: .file))
                    if let width = record.pixelWidth, let height = record.pixelHeight {
                        LabeledContent("Dimensions", value: "\(width) × \(height)")
                    }
                    if let seconds = record.duration {
                        LabeledContent("Duration", value: Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond)))
                    }
                }
                Section {
                    LabeledContent("Created", value: record.creationDate.formatted())
                    LabeledContent("Modified", value: record.modificationDate.formatted())
                    LabeledContent("Path in folder", value: record.relativePath)
                }
            }
            .navigationTitle("File Info")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(minWidth: 460, minHeight: 440)
    }

    private var kind: String {
        switch record.mediaKind {
        case .photo: "Photo"
        case .video: "Video"
        case .sharpScene: "SHARP Scene"
        }
    }
}
#endif
