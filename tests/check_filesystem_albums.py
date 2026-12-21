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

with tempfile.TemporaryDirectory(prefix="gallery-folders-") as temp:
    work = Path(temp)
    (work / ".delete").touch()
    binary = work / "FilesystemAlbumHostTests"
    subprocess.run([
        "swiftc", "-swift-version", "5", "-default-isolation", "MainActor",
        "-parse-as-library", str(gallery / "GalleryFilesystemModels.swift"),
        str(gallery / "GalleryFilesystemAlbumService.swift"),
        str(root / "tests/FilesystemAlbumHostTests.swift"), "-o", str(binary),
    ], check=True)
    subprocess.run([str(binary), str(work)], check=True)
