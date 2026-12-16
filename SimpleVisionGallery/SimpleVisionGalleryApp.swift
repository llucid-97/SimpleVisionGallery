import SwiftUI
#if os(visionOS)
import CompositorServices
import SplatCore
#endif

@main
struct SimpleVisionGalleryApp: App {
    #if os(visionOS)
    init() {
        ExperimentalSharpCoordinator.clearStaleFiles()
    }
    #endif

    var body: some Scene {
        WindowGroup("Simple Vision Gallery", id: GalleryMainWindow.sceneID, for: String.self) { _ in
            galleryContent
        } defaultValue: {
            GalleryMainWindow.value
        }
        #if DEBUG
        .windowResizability(CaptureSurfaceArgument.value?.hasPrefix("native-viewer") == true ? .contentSize : .automatic)
        #endif
        .defaultSize(width: 1320, height: 920)

        #if DEBUG
        WindowGroup("Native Viewer Fixture", id: "gallery-native-fixture") {
            if let capture = CaptureSurfaceArgument.value {
                if CaptureSurfaceArgument.usesNativeViewer(capture) {
                    GalleryNativeCaptureViewer(paired: capture.contains("-pair"),
                        portrait: capture.contains("-portrait"), lastLight: capture.contains("-last-light"),
                        showsMoreMenu: capture.contains("more-menu"))
                        .environment(\.galleryLightReduceTransparency, capture.contains("-reduced-transparency"))
                        .environment(\.galleryLightReduceMotion, capture.contains("-reduced-motion"))
                } else if capture != "close-gallery-windows" {
                    GalleryCaptureMainSceneRecovery()
                }
            }
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, _ in WindowPlacement(nil) }
        #endif


        WindowGroup("Photo Viewer", id: GalleryViewerWindows.sceneID, for: GalleryViewerWindowValue.self) { value in
            #if DEBUG
            if CaptureSurfaceArgument.value == nil {
                GalleryViewerWindowRoot(value: value.wrappedValue)
            }
            #else
            GalleryViewerWindowRoot(value: value.wrappedValue)
            #endif
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, context in
            if let existing = context.windows.last(where: { $0.id == GalleryViewerWindows.sceneID }) {
                return WindowPlacement(.trailing(existing))
            }
            return WindowPlacement(nil)
        }

        WindowGroup("Side by Side", id: GalleryViewerWindows.pairSceneID, for: GalleryViewerWindowValue.self) { value in
            #if DEBUG
            if CaptureSurfaceArgument.value == nil {
                GalleryViewerWindowRoot(value: value.wrappedValue)
            }
            #else
            GalleryViewerWindowRoot(value: value.wrappedValue)
            #endif
        }
        .windowStyle(.plain)
        .windowResizability(.contentSize)
        .defaultWindowPlacement { _, _ in WindowPlacement(nil) }

        #if os(visionOS)
        ImmersiveSpace(id: ExperimentalSharpSpace.id) {
            let scene = ExperimentalSharpCoordinator.shared.presentation
            CompositorLayer(configuration: ExperimentalSharpLayerConfiguration()) { layer in
                guard let scene else { return }
                SplatVisionRenderer.start(layer, sceneURL: scene.url, viewingModeOverride: scene.mode) { error in
                    Task { @MainActor in
                        ExperimentalSharpCoordinator.shared.rendererFailed(token: scene.token, message: error)
                    }
                } onStopped: {
                    Task { @MainActor in
                        ExperimentalSharpCoordinator.shared.rendererStopped(token: scene.token)
                    }
                }
            }
        }
        .immersionStyle(selection: .constant(.mixed), in: .mixed)
        #endif
    }

    @ViewBuilder private var galleryContent: some View {
        #if DEBUG
        if let capture = CaptureSurfaceArgument.value {
            CaptureSurface(id: capture)
        } else {
            GalleryView(isPresented: .constant(true)).frame(minWidth: 840, minHeight: 620)
        }
        #else
        GalleryView(isPresented: .constant(true)).frame(minWidth: 840, minHeight: 620)
        #endif
    }

}


#if os(visionOS)
/// Matches SharpSceneViewer's ContentStageConfiguration at the package pin.
private struct ExperimentalSharpLayerConfiguration: CompositorLayerConfiguration {
    func makeConfiguration(capabilities: LayerRenderer.Capabilities,
                           configuration: inout LayerRenderer.Configuration) {
        configuration.depthFormat = .depth32Float
        configuration.colorFormat = .bgra8Unorm_srgb
        configuration.isFoveationEnabled = capabilities.supportsFoveation
        let options: LayerRenderer.Capabilities.SupportedLayoutsOptions =
            capabilities.supportsFoveation ? [.foveationEnabled] : []
        let layouts = capabilities.supportedLayouts(options: options)
        if layouts.contains(.layered) {
            configuration.layout = .layered
        } else if layouts.contains(.shared) {
            configuration.layout = .shared
        } else {
            configuration.layout = .dedicated
        }
    }
}
#endif
