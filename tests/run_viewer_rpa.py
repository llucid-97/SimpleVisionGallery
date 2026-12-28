#!/usr/bin/env python3
# Target audience: Gallery maintainers. Run on the dedicated generated-data visionOS simulator only.
from pathlib import Path
import os
import json
import uuid
import shutil
import signal
import subprocess
import sys
import tempfile
import time

here = Path(__file__).resolve().parent / "viewer"
root = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip())
base = root / ".codex-tests"
receipt = base / "viewer-rpa-pass.json"


def clean_revision():
    if subprocess.check_output(["git", "status", "--porcelain"], cwd=root):
        return None
    return subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()


def publish():
    # The public CI runner cannot install the private rendering dependency. Publish only a
    # status on the tested commit, never screenshots, fixture data or simulator details.
    revision = clean_revision()
    if not revision or not receipt.exists() or json.loads(receipt.read_text())["commit"] != revision:
        raise SystemExit("Run viewer RPA on this clean commit before publishing its status")
    subprocess.run(["gh", "api", "--silent", "--method", "POST", f"repos/{{owner}}/{{repo}}/statuses/{revision}",
                    "-f", "context=gallery/viewer-rpa", "-f", "state=success",
                    "-f", "description=Simulator viewer taps, rendered controls and playback passed"], cwd=root, check=True)
    print(f"Published gallery/viewer-rpa for {revision}")


if sys.argv[1:] == ["--publish"]:
    publish()
    sys.exit(0)
if sys.argv[1:]:
    raise SystemExit("Use no arguments to run or --publish to post a completed local result")
sim = str(uuid.UUID(os.environ["GALLERY_SIMULATOR_UDID"])).upper()
bundle = os.environ["GALLERY_GENERATED_TEST_BUNDLE"]
if not bundle or bundle in {"com.llucid.simplevisiongallery", "meta.xla.simple-vision-tools"}:
    raise SystemExit("Use a dedicated generated-data bundle with Photos permission on a disposable simulator")
base.mkdir(exist_ok=True)
out = Path(tempfile.mkdtemp(prefix="viewer-rpa-", dir=base))
fixture = out / "fixture"
app = fixture / "SimpleVisionGallery"
derived = Path(os.environ.get("GALLERY_EXISTING_DERIVED_DATA", base / "viewer-derived"))
xcode = ["xcodebuild", "-project", str(fixture / "SimpleVisionGallery.xcodeproj"), "-scheme", "ViewerRPA",
         "-destination", "platform=visionOS Simulator,id=" + sim, "-derivedDataPath", str(derived),
         "-jobs", "2", "-skipPackageUpdates", "-scmProvider", "system", "-parallel-testing-enabled", "NO", "-collect-test-diagnostics", "never"]


def edit(file, before, after):
    path = app / "Gallery" / file
    text = path.read_text()
    if text.count(before) != 1:
        raise RuntimeError(f"Viewer fixture anchor changed in {file}: {before}")
    path.write_text(text.replace(before, after))


def build():
    shutil.copytree(root / "SimpleVisionGallery", app)
    (app / "SimpleVisionGalleryApp.swift").unlink()
    with (app / "Gallery/GalleryViewerStore.swift").open("a") as store:
        store.write("\n" + (here / "ViewerFixture.swift").read_text())
    (fixture / "ViewerTests").mkdir()
    (fixture / "ViewerTests/ViewerTests.swift").write_text(
        (here / "ViewerTests.swift").read_text().replace("RPA_RUN_ID", out.name))

    # Run the real viewer, native hosts, buttons and share flow. Supply a mono RealityKit preview,
    # a stand-in for the immersive placement, and enough time to exercise real share cancellation.
    edit("GalleryViewerMedia.swift", "let spatialVideo = video.isSpatialVideo",
         'let spatialVideo = video.isSpatialVideo || ProcessInfo.processInfo.arguments.contains("-reality")')
    edit("GalleryViewerView.swift", "            liveMediaStage(height: height)\n",
         """            liveMediaStage(height: height)
                .task(id: session.currentItem?.localIdentifier) {
                    await traceStage(media, session: session)
                }
""")

    # Replace both storage boundaries in the generated app. Real alert actions
    # dispatch their original arguments, but cannot touch Files or delete Photos.
    def intercept(file, signature, action):
        source = (app / "Gallery" / file).read_text()
        start = source.index(signature) + len(signature)
        end = source.index("\n    }", start)
        edit(file, signature + source[start:end], signature + "\n        ViewerRPADeleteIntent.record(" + action + ")")

    intercept("GalleryViewerView.swift",
              "    func deleteFile(_ record: GalleryFilesystemMediaRecord, permanently: Bool) {",
              'permanently ? "file-permanent" : "file-recycle", record.id')
    intercept("GalleryDeleteQueue.swift",
              "    func enqueuePermanentPhotosDelete(asset: PHAsset, sourceAlbumID: String?, sessionID: UUID? = nil) {",
              '"photos-permanent", asset.localIdentifier')

    edit("GalleryView.swift", "                var files: [URL] = []\n                for asset in assets {",
         """                if ProcessInfo.processInfo.arguments.contains("-slow-share") {
                    try await Task.sleep(for: .seconds(30))
                }
                var files: [URL] = []
                for asset in assets {""")
    edit("ExperimentalSharp/SharpHemisphereImmersiveView.swift", "    init(asset: HemisphereLayerAsset) {",
         "    init() {}\n    init(asset: HemisphereLayerAsset) {")
    coordinator = "ExperimentalSharp/ExperimentalSharpCoordinator.swift"
    edit(coordinator, "    var presentationToken: UUID? {", """    private let fixtureToken = UUID()
    private let fixturePlacement = SharpHemispherePresentation()
    var presentationToken: UUID? {
        if ProcessInfo.processInfo.arguments.contains("-sharp") { return fixtureToken }""")
    guard = "        guard presentationToken != nil, let request, request.owner == owner,"
    edit(coordinator, guard, """        if ProcessInfo.processInfo.arguments.contains("-sharp"),
           GalleryViewerStore.shared.session(owner)?.currentItem?.mediaType == .image { return fixturePlacement }
""" + guard)
    method = "    func inlinePortalBlocked(for owner: UUID) -> Bool {"
    edit(coordinator, method, method + '\n        if ProcessInfo.processInfo.arguments.contains("-sharp") { return true }')

    project = (root / "tests/native/project.yml").read_text().split("\nschemes:")[0]
    packages = (root / "project.yml").read_text().split("\npackages:\n")[1].split("\ntargets:\n")[0]
    project = project.replace("com.llucid.nonblocking-delete-measurement", bundle)
    project = project.replace("        CODE_SIGN_ENTITLEMENTS: ../measurement.entitlements\n", "")
    project = project.replace("\ntargets:\n", "\npackages:\n" + packages + "\ntargets:\n")
    (fixture / "project.yml").write_text(project + (here / "tests.yml").read_text())
    subprocess.run(["ffmpeg", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=960x540:rate=24",
                    "-t", "60", "-c:v", "libx264", "-preset", "veryfast", "-pix_fmt", "yuv420p", app / "fixture.mp4"],
                   check=True)
    subprocess.run(["ffmpeg", "-loglevel", "error", "-i", app / "fixture.mp4", "-frames:v", "1",
                    app / "fixture.png"], check=True)
    subprocess.run(["xcodegen", "generate"], cwd=fixture, check=True)
    subprocess.run(["swiftc", "-O", here / "FrameCheck.swift", "-o", out / "check"], check=True)
    with (out / "build.log").open("w") as log:
        subprocess.run(xcode + ["build-for-testing"], check=True, stdout=log, stderr=subprocess.STDOUT, timeout=900)


# Each case must render every named checkpoint. XCTest independently checks hit targets and results.
menus = "baseline more info after-more move after-move delete after-delete confirm after-confirm"
cases = {
    "single-avkit": menus, "paired-avkit": menus, "single-reality": menus, "paired-reality": menus,
    "files-bin": "baseline permanent after-permanent confirm-permanent after-confirm",
    "photos-bin": "baseline permanent after-permanent confirm-permanent after-confirm",
    "photos": "baseline more share after-share", "cancel": "baseline preparing share-error after-share-error",
    "sharp": "baseline spatial after-spatial scale after-scale",
}
labels = {
    "more": ["Shuffle"], "info": ["File Info", "Done", "Dimensions"], "move": ["Move Item", "Copy", "Cancel"],
    "delete": ["Move to Recycle Bin", "Cancel"], "permanent": ["Delete Permanently", "Cancel"],
    "confirm": ["Move to Recycle Bin", "Cancel"],
    "confirm-permanent": ["Delete Permanently", "Cancel"],
    "spatial": ["Spatial Scene", "Equirectangular"], "scale": ["Reset", "1.5"],
    "share": ["Save Video", "Save to Files"], "preparing": ["Preparing original files", "Cancel"],
    "share-error": ["Sharing was cancelled", "OK"],
}
frames = {f"{layout}-{step}": (layout, step) for layout, steps in cases.items() for step in steps.split()}


def capture():
    containers = Path.home() / "Library/Developer/CoreSimulator/Devices" / sim / "data/Containers/Data/Application"
    missing = set(frames)
    baseline = {}
    deadline = time.monotonic() + 30 * 60
    with (out / "test.log").open("w") as log:
        process = subprocess.Popen(xcode + ["test-without-building"], stdout=log, stderr=subprocess.STDOUT)
        try:
            while process.poll() is None:
                if time.monotonic() > deadline:
                    raise TimeoutError("Viewer RPA exceeded 30 minutes")
                for marker in containers.glob(f"*/tmp/{out.name}.frame"):
                    name = marker.read_text()
                    layout, step = frames[name]
                    live = step == "baseline" or step.startswith("after-")
                    expected = ["playing"] if layout.startswith("single-") else ["playing", "playing"]
                    if layout == "sharp":
                        expected = ["photo", "playing"]
                    if not live:
                        expected = []
                    # Give the compositor a frame after the presentation animation. Require observed
                    # playback, not a fixed delay or an AVPlayer that merely exists.
                    time.sleep(0.75)
                    until = time.monotonic() + 6
                    while True:
                        mounted = {}
                        for path in containers.glob(f"*/tmp/{out.name}-{layout}.*.live"):
                            try:
                                key, state = path.read_text().rsplit("\t", 1)
                            except FileNotFoundError:  # A just-dismissed stage was released.
                                continue
                            mounted[key] = state
                        states = sorted(mounted.values())
                        if states == expected or time.monotonic() >= until:
                            break
                        time.sleep(0.1)
                    # simctl can still be finishing after the PNG appears. Require a clean
                    # exit before releasing XCTest, within its 60-second capture handshake.
                    subprocess.run(["xcrun", "simctl", "io", sim, "screenshot", out / (name + ".png")],
                                   check=True, timeout=45)
                    print(f"Captured {name} with stages {states}", flush=True)
                    if states != expected:
                        raise RuntimeError(f"{name}: expected {expected}, observed {states}")
                    if step == "baseline":
                        baseline[layout] = set(mounted)
                    elif live and set(mounted) != baseline[layout]:
                        raise RuntimeError(f"{name}: viewer did not return to the original items")
                    intents = list(containers.glob(f"*/tmp/{out.name}-{layout}.*.intent"))
                    if step != "after-confirm" and intents:
                        raise RuntimeError(f"{name}: unconfirmed delete {intents[0].read_text()!r}")
                    if step == "after-confirm":
                        targets = list(containers.glob(f"*/tmp/{out.name}-{layout}.target"))
                        expected_action = ("photos-permanent" if layout == "photos-bin" else
                                           "file-permanent" if layout == "files-bin" else "file-recycle")
                        if len(intents) != 1 or len(targets) != 1:
                            raise RuntimeError(f"{name}: missing or duplicate intent/item record")
                        expected_id = targets[0].read_text()
                        actual = intents[0].read_text()
                        if actual != f"{expected_action}\t{expected_id}":
                            raise RuntimeError(f"{name}: expected one {expected_action} for {expected_id}, got {actual}")
                        print(f"Verified {layout}: one {expected_action} for the first pane item", flush=True)
                    missing.remove(name)
                    marker.unlink()
                time.sleep(0.1)
            if process.returncode or missing:
                raise RuntimeError(f"XCTest exit {process.returncode}, missing {sorted(missing)}. See {out}/test.log")
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=30)


def verify():
    for name, (layout, step) in frames.items():
        if step == "baseline" or step.startswith("after-"):
            args = ["single" if layout.startswith("single-") else "paired"]
        elif step == "more":
            args = ["preview", "Share"] if layout == "photos" else ["preview", *labels[step]]
        else:
            args = ["menu", *labels[step]]
        subprocess.run([out / "check", out / (name + ".png"), *args], check=True, timeout=120)


def stop(sig, _frame):
    raise SystemExit(128 + sig)


def main():
    print(f"Viewer RPA evidence: {out}", flush=True)
    signal.signal(signal.SIGTERM, stop)
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"]))["devices"]
    if not any(d["udid"] == sim and d["state"] == "Shutdown" for platform, entries in devices.items()
               if "xrOS" in platform or "visionOS" in platform for d in entries):
        raise SystemExit("Select a shut-down generated-data visionOS simulator by UDID")
    revision = clean_revision()
    if revision:
        receipt.unlink(missing_ok=True)
    build()
    subprocess.run(["xcrun", "simctl", "boot", sim], check=True)
    try:
        subprocess.run(["xcrun", "simctl", "bootstatus", sim, "-b"], check=True, timeout=240)
        capture()
    finally:
        subprocess.run(["xcrun", "simctl", "shutdown", sim], check=True)
    verify()
    if revision and revision == clean_revision():
        receipt.write_text(json.dumps({"commit": revision, "evidence": out.name}) + "\n")
    print(f"PASS Viewer RPA: {len(cases)} cases, {len(frames)} composited checkpoints")


if __name__ == "__main__":
    main()
