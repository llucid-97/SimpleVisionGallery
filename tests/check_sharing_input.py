#!/usr/bin/env python3
# Target audience: developers and release agents.
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
source = root / "GalleryShareExtension/GalleryShareInput.swift"
harness = root / "tests/sharing/ProviderHarness.swift"
extension = (root / "GalleryShareExtension/GalleryShareExtensionViewController.swift").read_text()
inbox = (root / "SimpleVisionGallery/Gallery/GalleryShareInbox.swift").read_text()
inbox_view = (root / "SimpleVisionGallery/Gallery/GalleryShareInboxView.swift").read_text()
project = (root / "project.yml").read_text()

assert 'UISegmentedControl(items: ["Photos", "Filesystem Gallery"])' in extension
assert "GalleryShareInbox.save(inputs)" in extension
assert "pendingBatches(in suppliedRoot" in inbox and "markImported" in inbox
assert "GalleryFilesystemAlbumService.shared.write" in inbox_view
assert "GalleryShareInbox.swift" in project

with tempfile.TemporaryDirectory(prefix="gallery-share-") as directory:
    binary = Path(directory) / "ProviderHarness"
    subprocess.run(
        ["swiftc", "-swift-version", "5", "-parse-as-library", str(source), str(root / "SimpleVisionGallery/Gallery/GalleryLeasedStaging.swift"), str(root / "SimpleVisionGallery/Gallery/GalleryShareInbox.swift"), str(harness), "-o", str(binary)],
        cwd=root,
        check=True,
    )
    subprocess.run([str(binary)], cwd=root, check=True)
