#!/usr/bin/env python3
# Target audience: Gallery maintainers. Test the actual viewer branch without requiring a headset.
from pathlib import Path
import subprocess
import sys
import tempfile

root = Path(sys.argv[1]) if len(sys.argv) > 1 else Path.cwd()
source = (root / "SimpleVisionGallery/Gallery/GalleryViewerView.swift").read_text()


def block(marker):
    start = source.index(marker)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        depth += (source[index] == "{") - (source[index] == "}")
        if depth == 0:
            return source[start:index + 1]
    raise ValueError(marker)


# A parallel RealityView can cover the sheet even when its player is paused.
stage = block("private func mediaStage(height:")
for renderer in ("GallerySpatialVideoView(", "GalleryNativeVideoPlayer(", "GalleryRealityImage("):
    if renderer in stage:
        raise SystemExit(f"{renderer} must be inside the live branch, never a sibling of the cover")

# Catch a host reintroduced outside the stage, including in a background or overlay.
live = block("private func liveMediaStage(height:")
content = block("private func mediaStageContent(height:")
for call, owner in (("liveMediaStage(height:", stage), ("mediaStageContent(height:", live),
                    ("GallerySpatialVideoView(", live), ("GalleryNativeVideoPlayer(", content),
                    ("GalleryRealityImage(", content)):
    # Count call sites only, excluding the function declaration.
    calls = source.count(call) - source.count("func " + call)
    if not calls or calls != owner.count(call):
        raise SystemExit(f"{call} escaped the viewer's live media branch")

for binding in ("moveTarget: $moveTarget", "pendingDelete: $pendingDelete",
                "moveSheetVisible: moveSheetVisible", "moreCovered: moreSessionID != nil || morePopoverCovered"):
    if binding not in source:
        raise SystemExit(f"Both viewer panes must receive window state: {binding}")

# SwiftUI may reset the item before the dismissal animation finishes.
if ".sheet(item: $moveTarget, onDismiss: { moveSheetVisible = false })" not in source or \
        ".onAppear { moveSheetVisible = true }" not in source:
    raise SystemExit("Move must keep both panes covered until sheet dismissal completes")

# Swift's if expressions let us execute the view builder with enum values for its three leaves.
probe = """
import Foundation
enum Surface { case live, blank, preview }
enum Color { static let black = Surface.blank }
func GalleryViewerMenuPreview(image: Int) -> Surface { .preview }
""" + block("enum GalleryMorePreviewPolicy") + """
struct Pane {
    let session = (id: UUID(), currentItem: Optional(Item()))
    struct Item { let cacheKey = "current" }
    let media = (menuPreviewKey: "current", menuPreview: Optional(1))
    var moveTarget: Int?
    var pendingDelete: Int?
    var moveSheetVisible = false
    var moreCovered = false
    var moreSessionID: UUID?
    func liveMediaStage(height: CGFloat) -> Surface { .live }
""" + block("private var mutationCovered:") + "\n" + block("private var mediaSurfaceCovered:") + "\n" + stage.replace("some View", "Surface") + """
    func check(_ expected: Surface) {
        precondition(mediaStage(height: 540) == expected, "Unexpected viewer surface: \\(self)")
    }
}
var move = Pane()
move.moveTarget = 1
move.check(.blank)
move.moveSheetVisible = true
move.moveTarget = nil
move.check(.blank)
move.moveSheetVisible = false
move.check(.live)

for bits in 0..<16 {
    var pane = Pane()
    if bits & 1 != 0 { pane.moveTarget = 1 }
    if bits & 2 != 0 { pane.pendingDelete = 1 }
    pane.moveSheetVisible = bits & 4 != 0
    pane.moreCovered = bits & 8 != 0
    pane.check(bits == 0 ? .live : .blank)
    if pane.moreCovered {
        pane.moreSessionID = pane.session.id
        pane.check(bits == 8 ? .preview : .blank)
    }
}
print("PASS Move, dismissal, Delete and More exclude live media in both viewer panes")
"""
with tempfile.TemporaryDirectory() as directory:
    path = Path(directory) / "main.swift"
    path.write_text(probe)
    subprocess.run(["swift", str(path)], check=True)
