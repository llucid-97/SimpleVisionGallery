<!-- Target audience: agents -->
# Generated native regression suite

Run `tests/run_native_transitions.py` through `agent_queue_mcp` on an exclusive host. Set `GALLERY_SIMULATOR_UDID` to a task-owned, shut-down visionOS Simulator, `GALLERY_GENERATED_TEST_BUNDLE` to a dedicated generated-data-only app bundle, and `GALLERY_SIMULATOR_TEST_TEAM` to the local signing team identifier. The runner builds a fresh copy of production source, installs and runs generated PhotoKit fixtures, then shuts down only the simulator it booted. Keep generated fixtures off personal libraries and Pali.

The suite checks Photos queue behavior across two viewer windows, delayed shared preparation, failures, exact item IDs, and warm navigation. A timeout or failed step is a failure. Timing uses programmatic actions and CADisplayLink. It does not prove headset appearance, hand-response time, or user comfort.

## Viewer menu RPA

Run `python3 tests/run_native_transitions.py` for release checks. It includes `python3 tests/run_viewer_rpa.py`, which can also run alone while working on menus. Use the same generated-data simulator and bundle as above. The bundle needs read/write Photos access. The viewer fixture adds synthetic clips to that simulator library. Use Xcode with the visionOS runtime, XcodeGen, ffmpeg and access to the project's pinned Swift packages. `GALLERY_EXISTING_DERIVED_DATA` may point at a dedicated test build cache.

The suite drives the real viewer with XCTest. It checks single and paired AVKit and RealityKit playback, the More menu, File Info, Shuffle, Move and Copy, recycle and permanent delete prompts, sharing and cancellation, plus the two spatial menus. It uses generated video, a real Photos asset, a photo beside a video and a stand-in for immersive placement. It does not run SHARP inference or prove stereo depth on hardware.

Each checkpoint holds the UI while the host captures the simulator display. The checker looks for visible control labels and the generated color bars. A separate probe checks that no live media stage stays mounted during presentation, even if paused or black. After dismissal it checks the original item in each pane and advancing player time.

The tests press Cancel and the destructive button separately. In the generated app, recorders replace the Files and Photos delete methods. Cancel must send no request. Confirmation must send the correct request once for the original item in the first pane. Screenshots and logs stay in the printed `.codex-tests/viewer-rpa-*` directory.

For an app PR, run on a clean commit, push it, then run `python3 tests/run_viewer_rpa.py --publish` before opening the PR. This command posts only the pass status for that commit to GitHub. If a PR already exists, rerun the failed workflow after publishing. GitHub checks for that status because its public Linux runner cannot build the private renderer or run visionOS. Re-run the suite after changing the commit. Never publish a result from another revision.

For each new viewer menu, update the inventory in `tests/check_viewer_modal_surfaces.py`, exercise it in `tests/viewer/ViewerTests.swift`, and declare the expected frames and visible labels in `tests/run_viewer_rpa.py`.
