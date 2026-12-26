<!-- Target audience: humans -->
# Simple Vision Gallery

Your photos in space, automatically.

A standalone gallery for Apple Vision Pro. Open a supported photo and it becomes a spatial scene without pressing a conversion button. Open several photos or videos at once, or arrange two slideshows side by side.

- Browse Photos albums, including large libraries, with paged media grids.
- Swipe through the album in its current order.
- Prepare upcoming items ahead of time; the spatial prefetch window defaults to five ahead, with two previous items kept ready. Preparation is shared and bounded across windows.
- Show ordinary videos in 2D and spatial videos with their native depth.
- Toggle a photo's spatial view, move items between albums, or send them to a recycle-bin album.
- Rename albums, find them with typo-tolerant search, and reuse your three recent move destinations across Photos and folders.
- Select all items or a range; Photos removal goes to the recycle bin. Delete permanently from inside the bin.
- Keep a persistent video-loop setting.
- Browse in the Cinema layout and choose your accent colour in Gallery Settings.
- Resize windows vertically while their width stays fixed.

Spatial scenes are viewing experiences generated on the headset. Photos that Apple's scene API cannot convert show their original image. Scene preparation is bounded and in memory; this app does not scan and convert your entire library at launch or create permanent converted files.

## Build

Requires Xcode 27 and visionOS 26.1 or later. The project is checked in; XcodeGen is only needed after changing `project.yml`.

```sh
xcodebuild -project SimpleVisionGallery.xcodeproj -scheme SimpleVisionGallery \
  -destination 'generic/platform=visionOS Simulator' \
  -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

For a signed headset build, select your Apple Developer team in Xcode's Signing & Capabilities tab. The bundle identifier is currently `com.llucid.simplevisiongallery`; it is registered under the release team.

The simulator uses native image and video components with mono fixtures. Generated spatial scenes and stereo appearance need a headset check.

For the next headset round, see [the short dogfooding guide](docs/dogfooding.md).

## Testing

Run the viewer album refresh check on macOS. It needs Swift, but no simulator or Photos access:

```sh
python3 tests/check_viewer_album_refresh.py
```

Run `python3 tests/run_core_checks.py` for the full host suite.

## Selecting a range

Choose **Select**, tap two items in either order, then choose **Select Between** above the grid or in the **More** menu. Gallery includes both endpoints and keeps earlier selections. Repeat for another range, or long pinch each endpoint to fill the range immediately.

## Folders

Choose **Albums → Add Folders** to link one or more directories. Browse their contents alongside your library in **Photos**. Use its menu to create a subfolder, relink an unavailable folder, or unlink it without deleting files. **Pre-Cooked Scenes** lives in the app’s Documents directory and is visible in Files.

Move or copy photos and videos between Photos and folders. When you move items from Photos to a folder, Gallery saves each file, then puts the original in **Recycle Bin**. You can delete them together later. Copy leaves the originals in place. In **Gallery Settings → Viewer**, turn off **Confirm Before Recycling Files** to send folder items straight to the bin from the viewer. Permanent deletion still asks for confirmation. Live Photos stay in Photos. For edited items and items with several resources, use Copy when available to keep the original and its edits in Photos. Deleted folder items appear in **Recycle Bin** and in Files under **RecycleBin**. Restore keeps both files if a name is already taken. Relink an unavailable folder before restoring. Open `.sharpscene` files directly with Experimental SHARP off or on. Scenes can move only between folders.

To share photos and videos from another app, choose **Save to Simple Vision Gallery**. Choose **Photos** to save directly or **Filesystem Gallery** to pick a folder the next time you open Gallery.

## App Store

Version 1.0.10 is [live on the App Store](https://apps.apple.com/app/id6821613011), free to download, released 12 October 2026. Version 1.0.11 was submitted for review on 27 October, with smoother slideshow handoff and clearer portrait and side-by-side controls. See [the release record](docs/app-store-release.md), [store listing](docs/app-store-listing.md), and [privacy policy](docs/privacy-policy.md).

## Origin

Extracted from the working PhotoKit Gallery in [SimpleVisionTools](https://github.com/llucid-97/SimpleVisionTools) at `bbb285c70f53f0d852165cd59bf4829a69a59a49`. This repository contains the native gallery and its shared design helpers. There is no embedded Python runtime or unrelated toolbox code.

Dual-view calibration is in Settings: set Inward yaw and Pitch in degrees, or Reset Angles to the original 10° inward yaw and 0° pitch. The saved angles apply to images, scenes and spatial videos. Tune scene comfort on the headset.

Core behavior and release regression requirements are in [Core requirements](docs/core-requirements.md).
