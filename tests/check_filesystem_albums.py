#!/usr/bin/env python3
"""Run the production bookmark, indexing and transfer code in a disposable folder."""
from pathlib import Path
import plistlib
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
gallery = root / "SimpleVisionGallery/Gallery"
with (gallery.parent / "Info.plist").open("rb") as stream:
    info = plistlib.load(stream)
assert info["UIFileSharingEnabled"] is True
assert info["LSSupportsOpeningDocumentsInPlace"] is True

# Check that both grid designs and both Move sheets use the production badge
# and order. The Swift harness exercises the comparator and mixed index mapping.
manager = (gallery / "GalleryManager.swift").read_text()
grid = (gallery / "GalleryView.swift").read_text()
cinema = (gallery.parent / "Design/GalleryCinemaDesign.swift").read_text()
viewer = (gallery / "GalleryViewerView.swift").read_text()
store = (gallery / "GalleryViewerStore.swift").read_text()
assert "case folders" not in manager and ".folders" not in grid + cinema
assert "allowedContentTypes: [.folder], allowsMultipleSelection: false" in grid
assert "GalleryFolderImportSheet" in grid
assert 'filesystemAlbum == nil ? "photo.on.rectangle.angled" : "folder.fill"' in manager
assert "album.sourceSymbol" in cinema and "album.sourceSymbol" in grid.split("struct GalleryMoveSheet:")[1]
assert viewer.count("album.sourceSymbol") >= 2  # recent and all destinations
assert "GalleryUnifiedOrder.albumPrecedes" in manager and "GalleryUnifiedOrder.albumPrecedes" in store
assert "GalleryUnifiedOrder.uniqueFiles(snapshots)" in manager.split("else if selectedAlbum.virtualScope == .photos {")[-1]
assert ".fileResourceIdentifierKey" in (gallery / "GalleryFilesystemAlbumService.swift").read_text()
filesystem_service = (gallery / "GalleryFilesystemAlbumService.swift").read_text()
filesystem_models = (gallery / "GalleryFilesystemModels.swift").read_text()
assert "relativeSubpath" in filesystem_models
assert "inspectFolder" in filesystem_service and "GalleryFolderImport" in filesystem_service
assert "includeRoot" in filesystem_service and "selected:" in filesystem_service
assert "resolvingSymlinksInPath" in filesystem_service
assert "GalleryUnifiedOrder.sorted" in manager and "manager.selectedIndexes.contains" in grid
assert "item.filesystemRecord != nil ? \"folder.fill\" : \"photo.on.rectangle.angled\"" in grid
assert "trashItem(" not in (gallery / "GalleryFilesystemAlbumService.swift").read_text()
assert "c7391125fbef129698ecf128fdcc50cff74cde38" in (root / "project.yml").read_text()
assert "maxSplats: nil" in (gallery / "ExperimentalSharp/ExperimentalSharpCoordinator.swift").read_text()

with tempfile.TemporaryDirectory(prefix="gallery-folders-") as temp:
    work = Path(temp)
    (work / ".delete").touch()
    binary = work / "FilesystemAlbumHostTests"
    subprocess.run([
        "swiftc", "-swift-version", "5", "-default-isolation", "MainActor",
        "-parse-as-library", str(gallery / "GalleryFilesystemModels.swift"),
        str(gallery / "GalleryFilesystemAlbumService.swift"),
        str(gallery / "GalleryFilesystemRecycleBin.swift"),
        str(gallery / "GalleryFilesystemThumbnailDiskStore.swift"),
        str(gallery / "GalleryUnifiedOrder.swift"),
        str(root / "tests/FilesystemAlbumHostTests.swift"), "-o", str(binary),
    ], check=True)
    subprocess.run([str(binary), str(work)], check=True)
