#!/usr/bin/env python3
# Target audience: Gallery maintainers. Run the production view decision on Swift/Linux too.
import ast
from collections import Counter
from pathlib import Path
import re
import subprocess
import sys
import tempfile

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.cwd()
gallery = root / "SimpleVisionGallery/Gallery"
source = (gallery / "GalleryViewerView.swift").read_text()


def block(marker, text=source):
    start = text.index(marker)
    brace = text.index("{", start)
    depth = 0
    for index in range(brace, len(text)):
        depth += (text[index] == "{") - (text[index] == "}")
        if depth == 0:
            return text[start:index + 1]
    raise ValueError(marker)


# A paused, transparent or black sibling still occludes SwiftUI on visionOS.
stage = block("private func mediaStage(height:")
live = block("private func liveMediaStage(height:")
content = block("private func mediaStageContent(height:")
for call, owner in (("liveMediaStage(height:", stage), ("mediaStageContent(height:", live),
                    ("GallerySpatialVideoView(", live), ("GalleryNativeVideoPlayer(", content),
                    ("GalleryRealityImage(", content), ("SharpPortalRealityView(", content),
                    ("SharpSceneArchivePreview(", content)):
    calls = source.count(call) - source.count("func " + call)
    if not calls or calls != owner.count(call):
        raise SystemExit(f"{call} escaped the viewer's live media branch")

for binding in ("presentation: presentation,", "sharing: sharing,",
                ".sheet(item: $presentation.moveTarget, onDismiss: { presentation.moveSheetVisible = false })",
                ".onAppear { presentation.moveSheetVisible = true }"):
    if binding not in block("struct GalleryViewerWindowRoot: View"):
        raise SystemExit(f"Both panes must keep the window covered through dismissal: {binding}")

# Every new kind of viewer presenter needs an actual simulator interaction and a visible checkpoint.
# Follow view references into other files so extracting a new subview doesn't avoid this inventory.
views = {}
for path in (root / "SimpleVisionGallery").rglob("*.swift"):
    text = path.read_text()
    for match in re.finditer(r"\bstruct\s+(\w+)[^\n{]*:\s*(?:SwiftUI\.)?View(?:Modifier)?\s*\{", text):
        views[match[1]] = block(match[0], text)
queue = ["GalleryViewerWindowRoot", "GallerySharingModifier"]
seen = set()
actual = Counter()
while queue:
    view = queue.pop()
    if view in seen:
        continue
    seen.add(view)
    body = re.sub(r"//[^\n]*", "", views[view])
    queue.extend(item for item in re.findall(r"\b[A-Z]\w*", body) if item in views)
    for match in re.finditer(r"\.(?:alert|confirmationDialog|sheet|fullScreenCover|contextMenu|popover|fileImporter|fileExporter|inspector)\s*(?=[({])|\b(?:Menu|ShareLink|Picker|PhotosPicker)\s*(?=[({])|\.viewerPopover\(\.\w+", body):
        actual[view, match[0].strip()] += 1
routes = {
    ("GalleryViewerWindowRoot", ".alert"): "delete",
    ("GalleryViewerWindowRoot", ".sheet"): "move",
    ("GalleryViewerPane", ".viewerPopover(.more"): "more",
    ("GalleryViewerPane", ".viewerPopover(.spatial"): "spatial",
    ("GallerySharpControlBar", ".viewerPopover(.scale"): "scale",
    ("GalleryFilesystemInfoButton", ".sheet"): "info",
    ("GallerySharingModifier", ".sheet"): "share",
    ("GallerySharingModifier", ".alert"): "share-error",
}
if actual != Counter(routes.keys()):
    raise SystemExit(f"Update viewer RPA for changed presenters. New {actual-Counter(routes.keys())}, missing {Counter(routes.keys())-actual}")

# Keep the inventory tied to both the XCTest interaction checkpoint and the
# runner's composited label check. This catches a route that is inventoried but
# never exercised, and a checkpoint that captures a frame without checking its UI.
rpa = Path(__file__).resolve().parent
tests = (rpa / "viewer/ViewerTests.swift").read_text()
runner = ast.parse((rpa / "run_viewer_rpa.py").read_text())
labels = next(ast.literal_eval(node.value) for node in runner.body
              if isinstance(node, ast.Assign) and getattr(node.targets[0], "id", "") == "labels")
checkpoints = set(re.findall(r'\btry checkpoint\("([^"]+)"\)', tests))
for route in {*routes.values(), "preparing", "permanent", "confirm", "confirm-permanent"}:
    if route not in checkpoints or not labels.get(route):
        raise SystemExit(f"Missing viewer RPA interaction or screen labels for {route}")

# Swift's if expressions let us execute the real view builder with enum values for its leaves.
sharing = (gallery / "GalleryView.swift").read_text()
probe = """
import Foundation
enum Surface { case live, blank, preview }
enum Color { static let black = Surface.blank }
func GalleryViewerMenuPreview(image: Int) -> Surface { .preview }
typealias GalleryViewerMoveTarget = Int
typealias GalleryViewerDeleteTarget = Int
struct Sharing {
    var isPreparing = false
    var activityVisible = false
    var payload: Int?
    var error: String?
""" + block("var isPresenting: Bool", sharing) + """
}
""" + block("enum GalleryMorePreviewPolicy") + "\n" + block("private final class GalleryViewerPresentation").replace("private final class", "final class") + """
struct Pane {
    let session = (id: UUID(), currentItem: Optional(Item()))
    struct Item { let cacheKey = "current" }
    let media = (menuPreviewKey: "current", menuPreview: Optional(1))
    let presentation: GalleryViewerPresentation
    var sharing: Sharing
    func liveMediaStage(height: CGFloat) -> Surface { .live }
""" + block("private var mediaSurfaceCovered:") + "\n" + stage.replace("some View", "Surface") + """
    func check(_ expected: Surface) {
        precondition(mediaStage(height: 540) == expected, "Unexpected viewer surface: \\(self)")
    }
}
for bits in 0..<128 {
    let state = GalleryViewerPresentation()
    var share = Sharing()
    if bits & 1 != 0 { state.moveTarget = 1 }
    if bits & 2 != 0 { state.pendingDelete = 1 }
    state.moveSheetVisible = bits & 4 != 0
    share.isPreparing = bits & 8 != 0
    if bits & 16 != 0 { share.payload = 1 }
    share.activityVisible = bits & 32 != 0
    if bits & 64 != 0 { share.error = "failed" }
    let owner = Pane(presentation: state, sharing: share)
    let other = Pane(presentation: state, sharing: share)
    owner.check(bits == 0 ? .live : .blank)
    for route in [GalleryViewerPresentation.Popover.more(owner.session.id), .scale(owner.session.id), .spatial(owner.session.id)] {
        state.popover = route
        owner.check(bits == 0 && route == .more(owner.session.id) ? .preview : .blank)
        other.check(.blank)
        state.visiblePopover = route
        state.popover = nil
        owner.check(.blank)
        other.check(.blank)
        state.visiblePopover = nil
        other.check(bits == 0 ? .live : .blank)
    }
}
print("PASS All viewer presenters exclude live media in both panes through dismissal")
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "main.swift"
    path.write_text(probe)
    subprocess.run(["swift", str(path)], check=True)
