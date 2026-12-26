import SwiftUI

struct GalleryAboutView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var firstFAQExpanded: Bool

    init(expandFAQ: Bool = false) {
        _firstFAQExpanded = State(initialValue: expandFAQ)
    }
    private let repository = URL(string: "https://github.com/llucid-97/simple-vision-gallery")!
    private let issues = URL(string: "https://github.com/llucid-97/simple-vision-gallery/issues")!
    private let support = URL(string: "mailto:agim.gershom@gmail.com")!
    private let discord = URL(string: "https://discord.gg/KPtkqpV3Dd")!

    private var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "1.0.0"
        return "Version \(version)"
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Simple Vision Gallery").font(.title2.weight(.semibold))
                    Text("Spatial scenes, together.").foregroundStyle(.secondary)
                    Text(version).monospacedDigit().accessibilityIdentifier("gallery-about-version")
                }
                Section("Frequently Asked Questions") {
                    DisclosureGroup("How do spatial scenes work?", isExpanded: $firstFAQExpanded) {
                        Text("Open a photo and Gallery prepares a spatial scene on your device. Use the photo button below it to switch between spatial and 2D views. Some images cannot be converted and remain available in 2D.")
                    }
                    DisclosureGroup("Can I open more than one photo?") {
                        Text("Yes. Open more viewers or use Side by Side in a slideshow. Each viewer keeps the order it was opened with. Swipe left or right to browse.")
                    }
                    DisclosureGroup("What are Photos and Unfiled?") {
                        Text("Photos brings together your Photos library, linked folders and pre-cooked scenes. It excludes items in Recycle Bin. Unfiled contains media that is not in a regular Photos album. These are virtual views; Gallery does not create extra albums for them.")
                    }
                    DisclosureGroup("Does moving or removing an item delete it?") {
                        Text("Moving between Photos albums changes album membership. Moving to a folder saves the file, then puts the Photos original in Recycle Bin. Choose Copy to leave the original in place.")
                    }
                    DisclosureGroup("How do I use folders?") {
                        Text("Choose Albums, then Add Folders. Unlinking a folder keeps its files. You can also manage Pre-Cooked Scenes in Files.")
                    }
                    DisclosureGroup("How does Recycle Bin work?") {
                        Text("Recycle Bin shows deleted Photos items and folder files together. Restore returns a file to its original folder and keeps both copies if the name is taken. Relink an unavailable folder before restoring.")
                    }
                    DisclosureGroup("Are spatial scenes saved permanently?") {
                        Text("Generated scenes stay in a shared, limited memory cache. Gallery prepares nearby items while you browse. You can change how many it keeps ahead and behind in Settings.")
                    }
                }
                Section("Project and Known Issues") {
                    Link(destination: discord) { Label("Discord Feedback", systemImage: "bubble.left.and.bubble.right") }
                        .accessibilityIdentifier("gallery-about-discord")
                    Link(destination: support) { Label("Email Support", systemImage: "envelope") }
                        .accessibilityIdentifier("gallery-about-support")
                    Link(destination: issues) { Label("Known Issues", systemImage: "ladybug") }
                        .accessibilityIdentifier("gallery-about-issues")
                    Link(destination: repository) { Label("GitHub", systemImage: "chevron.left.forwardslash.chevron.right") }
                        .accessibilityIdentifier("gallery-about-github")
                    Text("The public GitHub page hosts support information and issue reports.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    NavigationLink("Privacy Policy") { GalleryPrivacyView() }
                        .accessibilityIdentifier("gallery-about-privacy")
                    NavigationLink("Third-Party Licenses") { GalleryLicensesView() }
                        .accessibilityIdentifier("gallery-about-licenses")
                }
            }
            .scrollContentBackground(.hidden)
            .galleryLightBackdrop(cornerRadius: 24)
            .navigationTitle("About")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .frame(minWidth: 520, idealWidth: 620, minHeight: 560, idealHeight: 740)
        .accessibilityIdentifier("gallery-about")
    }
}

struct GalleryPrivacyView: View {
    var body: some View {
        List {
            Section {
                Text("Developer: Gershom Agim")
                Text("Effective date: 11 October 2026").foregroundStyle(.secondary)
                Link("Read the policy online", destination: URL(string: "https://llucid-97.github.io/simple-vision-gallery/privacy.html")!)
            }
            Section("Your Photos Library") {
                Text("Gallery uses Apple PhotoKit to show the photos, videos, and albums you allow it to access. Read and write access lets you create, rename, and organize albums and move items to Recycle Bin. You can change access in visionOS Settings.")
                Text("Spatial scenes are generated on your device and kept in a limited memory cache. Gallery does not save permanent converted copies to Photos.")
                Text("Deleted Photos items stay in a Photos album named Recycle Bin. Permanent deletion is available inside the bin. Photos may keep deleted items in Recently Deleted. Album changes and deletions may sync through iCloud Photos if you use it.")
            }
            Section("Folders") {
                Text("Gallery uses the folders you link. Shared files wait in the app’s inbox until you choose where to save them. Files in the app’s Documents folder are also visible in Files. Deleted folder files stay in RecycleBin in Files until you restore or permanently delete them. Back up app files before deleting the app.")
            }
            Section("Collection and Sharing") {
                Text("Gallery does not send your photos, videos, or preferences to the app developer. It has no accounts, advertising, analytics, tracking, or developer-run network service.")
                Text("Apple Photos may download originals from iCloud when Gallery opens them. Apple handles Photos and iCloud data under your settings and Apple's terms.")
            }
            Section("Local Settings") {
                Text("Gallery stores settings on your device, including accent color, album visibility and order, media filters, recent move destinations, thumbnail size, spatial prefetch, and video looping. Removing the app removes app-local settings. Changes made to your Photos library remain in Photos.")
            }
            Section("Contact") {
                Link("Questions or privacy requests: agim.gershom@gmail.com", destination: URL(string: "mailto:agim.gershom@gmail.com")!)
                Text("If you contact support by email or Discord, the developer receives the information you include and uses it to respond.")
            }
        }
        .scrollContentBackground(.hidden)
        .galleryLightBackdrop(cornerRadius: 24)
        .navigationTitle("Privacy Policy")
    }
}

struct GalleryLicensesView: View {
    var body: some View {
        List {
            Section("Software") {
                Text("This app does not bundle third-party software libraries. It uses Apple's system frameworks, including SwiftUI, PhotoKit, AVFoundation, RealityKit, and ImageIO, provided by visionOS.")
            }
            Section("Artwork") {
                Text("The app logo is original artwork. Interface symbols are Apple SF Symbols provided by the system. Your photos and videos remain yours.")
            }
        }
        .scrollContentBackground(.hidden)
        .galleryLightBackdrop(cornerRadius: 24)
        .navigationTitle("Third-Party Licenses")
    }
}
