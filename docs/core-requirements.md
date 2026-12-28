<!-- Target audience: humans and agents -->
# Core requirements

These are the Gallery behaviors we protect on every release. They apply to Photos and linked folders equally. They are required review checks before full-send. This list grows when Gershoma adds a requirement.

## Fast browsing stays fast

Navigating to locally available, prepared media must reuse that work, with no repeat fetch, decode or scene generation. For warm video, maintain the accepted roughly 50–100 ms first-visible-frame baseline below. Less than 50 ms remains a stretch goal, not a release requirement for video. Prepared still images and mutation action handling retain their existing under-50 ms aims. Report samples and worst cases, not just an average: a cache hit followed by a blocked render thread fails too.

Keep ahead/behind preparation working across navigation, shuffle, album changes, move, delete, bin actions, settings changes and multiple windows. Unrelated mutations must not discard prepared next items or block rendering. A same-byte membership change must not force decoding again. Shared work must survive one window cancelling while another still needs it. Closed windows must give back their cache share.

Video lookahead uses one global speculative player across Photos and folder items. Prepare only the next video at full quality; rely on existing library metadata for later videos until they become next. Wait for both the item and player to become ready, preroll at rate 1 while paused and muted, and let the first foreground window take that player and item. Other windows create independent players over the shared asset and lease. A short forward-buffer duration is only an AVFoundation hint, not a RAM cap; restore normal adaptive buffering on foreground handoff. Keep this decoder slot separate from the 20-item/80-million-pixel still-image cache. Cancel stale warm work and release its player on close, unlink, Photos revocation or memory warning.

Cold media, network downloads, scene generation and intentional privacy invalidation can take time. Label those cases separately; they are not excuses to call a warm miss a pass. Lost folder access and revoked Photos access must clear protected content immediately. Restoring access rebuilds demand and prepares again. Keep preparation bounded: 20 results, 80 million pixels and two preparation jobs shared across windows. Do not gain speed by growing unbounded caches.


### Accepted warm-video performance baseline

Gershoma accepted build `3ca9061078dcf1fb8a1223104ceff07ffefed7ad` ([PR #30](https://github.com/llucid-97/SimpleVisionGallery/pull/30)) on Pali on 15 November 2026 as fast enough. Preserve that experience in future updates. The headset acceptance is a user judgment; no numeric headset latency was measured.

| Measurement | Accepted reference |
| --- | --- |
| Navigation action → first visible video pixels, warm Simulator sample | 48.68–99.23 ms; median 75.96 ms; 10 transitions |
| First warm transition in that run | 76.19 ms; initial cold open excluded |
| Practical target for comparable warm-video checks | Roughly 50–100 ms, aiming for 100 ms or less |

The ten visible-frame upper bounds were `76.19, 75.73, 82.40, 84.47, 64.16, 48.68, 73.02, 99.23, 70.18, 97.24` ms. They came from the production viewer's navigation/load/cache path over generated local video fixtures: alternating eight-second, 1920×1080, 30 fps mono videos, using the spatial-video Simulator preview, Xcode 27.0 and visionOS 26.1 Simulator. The same warmed player and fitted native entity reached the foreground in every transition. Video-to-video reuse was measured; image-to-video timing was not established by this run.

The measurement used visible source pixels and ScreenCaptureKit display timestamps on the same verified host clock. Each sample is an upper bound with a 16.67–21.08 ms last-negative/first-positive frame gap. An earlier candidate run had a 156 ms first warm sample. These results are a realistic reference, not a guarantee that every transition is under 100 ms.

For changes affecting loading, playback, preparation or window lifecycle:

- Compare at least ten warm transitions, including the first warm transition, against the accepted build under matched fixtures, build configuration, machine, capture method and workload. Keep cold, network and privacy-invalidated cases separate. Test the affected Photos/folder, mixed-media and multi-window transitions as well; the measured sample does not prove those timings.
- Measure navigation → visible pixels. Player readiness, attachment, playback-clock progress and cache hits are diagnostic values, not substitutes. Never subtract marker or capture latency to claim the target.
- Report every sample, median, maximum, frame gaps, source revision and tested states. Investigate repeatable moves beyond roughly 100 ms, a consistent slowdown against the matched baseline, or newly visible stalls. Preserve isolated outliers and repeat the comparison before blaming a code change; do not turn one noisy sample into a universal pass or failure.
- Reviewers must record that comparison or explain why a change cannot affect this path. Keep the existing image, mutation, privacy and memory contracts. Do not trade full quality, spatial playback, correct item identity or bounded resources for a timing score.

The video host stays mounted across consecutive videos and unmounts for images: overlapping native RealityViews hid photos in the generated control, and opacity did not fix it. Preserve photo visibility when changing this arrangement. Actual spatial appearance, memory behavior and headset responsiveness still require the owner's test when affected; Simulator mono results do not establish them.

## Viewer controls stay above media

Every Gallery menu in a viewer window must stay visible and accept taps while media is playing. Cover the live media in **both** panes for the whole presentation, including nested screens and dismissal. Pausing a player or raising the SwiftUI layer can still leave a native surface in front. Only More may show a flat preview of its own current item. Keep the original items, playback intent and prepared media.

The core suite checks the viewer state and presenter inventory. The [native RPA suite](../tests/native/README.md) taps the real controls and checks the composed image on a visionOS simulator. A new presenter needs a user action, a visible control, an expected effect and a return check. Run this suite on the exact change before sending a build to the headset. Keep simulator and physical headset evidence separate.

## Move feels as immediate as Delete

After choosing a Move destination, capture the exact displayed item and destination, advance at once and keep navigation usable while the move runs. Repeated moves queue without losing or retargeting an item. Hide pending removals in the source playlist/grid and sibling windows. Work runs off the UI thread; library or folder writes and later metadata refreshes must not freeze the next frame.

A failed item returns with an error; successful items stay moved. Keep queue order, visible pending counts and the existing delayed Photos warning. Cancellation and crashes must never move an untapped item or leave a partial destination file. Preserve each source's move semantics and Photos system prompts. Test new and existing destinations in viewer and grid, Photos and folders.

## Split Videos

In an album or linked folder, open **… → Tools → Split Videos…**. The sheet lists videos strictly longer than the saved maximum. Segment length is a target in seconds. Cuts follow nearby keyframes. One to four workers can export chunks at once. Check the count, sizes, durations and cached chunks before confirming. Cloud-only sizes may be unknown.

Keep verified chunks and a manifest after failure or cancellation. Resume only when the source, settings, planned ranges and verified bytes match. Check each chunk’s size, readable media tracks, format and duration. Verify continuous coverage and all destination copies before retiring the original. A changed source or incomplete batch must keep the original.

- Write numbered MOV files beside the source without overwriting existing files. Preserve dates, refresh the folder index and use Gallery’s Recycle Bin. Keep the parent bookmark active for a linked child.
- In Photos, add all chunks to the same album, preserve creation date, location and favorite status, and check membership and bytes. Deleting the original moves it to Recently Deleted across the library. Explain this before starting.

Run `python3 tests/check_split_videos.py` with ffmpeg and the macOS SDK. Check PhotoKit permission changes, system deletion prompts and spatial video playback separately on a device with generated media.

## Folders and Photos deletion

Albums shows linked folders, Pre-Cooked Scenes and Photos albums together. Use `folder.fill` and `photo.on.rectangle.angled` on album cards, Move and Copy destinations, and bin items. Add Folders picks one folder. Link it immediately if it has no visible subfolders. Otherwise offer its immediate visible subfolders and an optional parent in one batch. Skip duplicates, hidden folders, packages and symlinks. Each child keeps the picked parent’s bookmark and its own relative name. Keep Import .sharpscene, Create Subfolder, Relink and Unlink available without Photos access. Mark unavailable folders and keep every file when unlinking.

Keep parent and child folders as separate albums. Skip duplicate links by canonical path or file resource identifier, including aliases of a selected root. Photos shows each underlying file once, preferring the shortest relative path and breaking ties by stable record ID. Move and deletion remove the old entry from all overlapping albums in memory and on disk. Keep separate hard links that still exist.

Photos combines images, videos and SHARP scenes from all available folders with Photos assets. Sort, filter, search, select and open one shared order. Scenes can move or copy only to folders. Open cached folder metadata before background reconciliation. Reuse unchanged entries by album ID, relative path, size and modification date. Keep thumbnail decoding off the main actor and bound memory and disk use.

After a Photos-to-folder move saves the file, move the unchanged original to the Photos Recycle Bin album without deleting it from the library. Remove only the source album membership. Copy leaves memberships unchanged. The viewer may skip confirmation for recycling files when the user turns it off. Permanent deletion still requires confirmation.

Folder deletion moves original bytes into a visible `Documents/RecycleBin/<UUID>/` entry with recovery metadata. Restore to the original subfolder without overwriting any file. If the folder is unavailable or unlinked, keep the entry and show the error. Restore Photos items by removing their bin membership. Permanent deletion and Empty Bin freeze the reviewed items from both stores. Empty Bin includes filtered-out entries. Cancel changes nothing.

## Recent Move albums work for both stores

Remember the last N successful Move destinations for Photos albums and folders. Use the same recency order and limit, remove duplicates, and move a reused destination to the front. Names are display values, not identity. Filter unavailable, deleted, source and reserved-bin destinations. Preserve existing Photos history when upgrading.

## Sharing preserves supplied media

The incoming Share extension accepts supported photo and video representations and saves a copy to the chosen Photos or folder destination without decoding or recompressing it. Folder shares wait in the App Group inbox for a destination. Keep unsaved items recoverable after errors. It uses a safe sender filename when available, leaves the source untouched and requests Photos add permission only for the Photos destination. Cancel dismisses promptly while staged files remain until an in-flight provider callback finishes. The existing Photos grid and viewer Share actions continue to export original resources.

`python3 tests/check_sharing_input.py` verifies concrete image-type selection, suggested and fallback filenames, temporary-provider callback lifetime, exact copied bytes, unsupported input and provider failures.


## SHARP portal preparation

The most recently active viewer sets the order. Once the current item loads, prepare the current photo, then the first photo ahead, then the first behind within the viewer’s configured windows. Skip videos and duplicate sources. Fill two slots in that order, using the previous photo when a slot remains. An open inline portal allows one adjacent photo, forward first. A new viewer opens photos in SHARP when the experiment is on. Swiping while SHARP is selected uses a cached portal or joins a matching pass, with the original visible while a portal prepares. Choosing Original keeps the viewer in mono across swipes. A cache hit preserves useful neighbor work. Cancel and drain stale work before starting another pass. Never schedule ERP automatically.

Use one converter and one prediction or bake at a time across the app. Decode at full resolution and keep all splats. Reuse one baker for 2D conversions, and release it on disable, memory warning or last viewer exit. Bake directly into a `PortalLayerAsset` with a compact sRGB atlas and a minimum page alpha of 1/255. The shared in-memory LRU holds at most two assets and 768 MiB total by `estimatedBytes`. The displayed portal remains usable even if it cannot fit in cache. Invalidate affected assets and work on unlink, removal, revision change or Photos access loss.

Cache a small, blurred, edge-clamped backdrop with each 2D portal. Reuse the oriented decode and count the backdrop against the byte limit. Fade only the outer 4% on each side into the backdrop. Keep the central 92% × 92% unchanged. If the backdrop is unavailable, show the original layers without fading.

Keep the FP16 model warm after 2D preparation finishes while SHARP has an active viewer. Stop lookahead and unload the model at each of these transitions.

- The last active viewer closes or leaves the active scene. Brief inactivity stops 2D lookahead but lets a foreground ERP run continue. Cancel generation when its window enters the background or disappears.
- ERP starts. Drop cached 2D portal assets and the baker, invalidate pending cache admissions, and keep viewer demand for when ERP closes. Release the warm model before ERP, then unload again after the last crop and before merge, or as the crop loop exits on error or cancellation. Keep it unloaded throughout immersive presentation.
- Compare Apple starts. Finish unloading before requesting the Apple scene. Wait for comparison cleanup before resuming.
- Experimental SHARP turns off. Empty the cache and finish inline cleanup before restoring the saved Apple setting.
- A memory warning arrives. Drop cached entries, the baker and pending speculative demand. Keep the foreground portal and any work preparing it alive. If ERP is running, let the crop loop handle model unload. Resume on navigation or after the viewer settles, once model unload and portal upload finish.

### Reading ERP diagnostics

The temporary file `tmp/sharp-portal-diag.log` holds up to 64 KiB of numeric CSV. Version 2 uses the following rows. Crop indexes start at zero. The viewer counts from one. Index -1 means before the first crop and -2 means all crops have been spooled.

| Event | Row |
| --- | --- |
| Start | `2,6,cropCount` |
| Crop spooled | `2,5,cropIndex,cropCount,physFootprintMiB,availMemMiB,cropMs` |
| Cancel | `2,7,cancelReason,cropIndex` |
| Error | `2,8,category,code,cropIndex,physFootprintMiB,availMemMiB` |
| Finish | `2,9,totalMs,retainedSplats` |
| Hemisphere baked | `2,10,estimatedMiB,totalTileCount,bakeMs,physFootprintMiB,availMemMiB` |

Cancel reasons are 0 unexpected cancellation, 1 navigation, 2 switch to inline, 3 disappearance, 4 background, 5 SHARP disabled, 7 Photos access revoked, 8 removed item and 10 Photos source changed.

Error categories are 0 other, 1 SHARP export, 2 converter, 3 resampling, 4 merge, 5 pipeline, 6 Core ML, 7 Cocoa and 8 POSIX. Export codes are 1 invalid opacity, 2 other nonfinite field, 3 invalid covariance, 4 invalid shape, 5 invalid camera and 6 unsupported data type. Other categories use the numeric NSError code. Finish includes cache hits and measures preparation through the open attempt. It does not confirm visible pixels.

## Scripted transition coverage

Maintain a code-backed inventory of the implicit loading states and every reachable transition. When code adds a transition, add its test. Use a controlled backend for delays/failures and generated real PhotoKit/folder fixtures for store boundaries. A source-string check alone does not prove runtime behavior.

| Start or event | Required result |
| --- | --- |
| Album or folder → Split Videos → cancel or fail → retry | Keep the original and verified cache. Reuse matching chunks, verify every output, then bin the original and clear its cache. Check direct and parent-linked folders, collisions, and Photos membership. |
| Pick parent → link selected children → reopen → lose access → relink → remove album | Keep the album ID and date added. Skip hidden files, packages and symlinks. Unlinking leaves files intact. Run `python3 tests/check_filesystem_albums.py`. |
| Link parent, child and alias → browse Photos → move or recycle → reopen | Keep two albums and one Photos item per file. Check all cached paths before rescanning with `python3 tests/check_filesystem_albums.py`. |
| Copy or move a file → collision or failed write | Keep both names on collision. Keep the source on failure. Only retire an unchanged source after the destination commits. The host check covers folder operations and destination policy. Verify real Photos writes separately. |
| Import or open a .sharpscene → browse → move | Save the import in Pre-Cooked Scenes. Render embedded thumbnails and play local `.portal2d`/`.hemisphere180` archives in under 0.3 seconds from open to visible pixels via `SharpSceneArchive` without Core ML or the Experimental SHARP toggle. Only offer filesystem destinations for the scene. Check Files and AirDrop on a headset. |
| Folder photo or video → swipe → return to foreground | Keep folder access active during reads and playback. Refresh the index on return. Check Apple Spatial Scenes, SHARP and video playback with a linked folder on a headset. |
| Cold open → load → ready → prepare ahead/behind | Current completes; ordered next/previous demand starts and stays within bounds. |
| Ready → Next/Previous, wrap, shuffle or sort | Correct item, warm reuse, no stale completion replacing the current surface. |
| Preparing → foreground promotion → rapid next/cancel | Join wanted work; cancel only work with no consumers; foreground is not starved. |
| One window → two windows → close/background/resume either | Shared request remains live for remaining consumers; fair budgets recover; resumed demand runs. |
| Playing video → More → Info, Shuffle or Share | More opens from the three dots. File Info, Share, preparation, cancellation and errors stay above both panes. |
| Playing video → Move or Delete → Cancel | Copy changes the sheet title. Recycle and both permanent deletion alerts remain usable. Cancel returns to the same items and playback. |
| Photo beside video → hold Spatial Scene or open Scale | Both choices and scale presets are legible and respond. Closing restores the photo and playing video. |
| Show or dismiss Settings, toggle Original/Scene | Preparation and scene identity stay correct. |
| Experimental SHARP off → on → off | SHARP intent defaults on in a new viewer when the experiment is enabled. Turning it off clears that intent and restores the prior Apple Spatial Scene preference and lookahead. |
| SHARP tap → show or close inline | Use the baked layers in a rounded RealityView portal inside the photo window. Check the center stays sharp and leaning sideways reveals blurred edge colors. Original releases the live presentation. Compare Apple keeps the same photo and returns to the baked portal. |
| ERP menu → generate → open → close or retry | After model unload, bake all ERP splats into five depth-layered faces with a 2048 px front face. Show the unmasked hemisphere in a RealityView inside the ImmersiveSpace. Drop all faces on dismissal, access loss or upload failure. Run seven 90° depth-only crops before the 19 high_ppd crops at 48°. Show the opaque source photo behind the front hemisphere when available. Check room passthrough behind the viewer and playback of older archives without a backdrop. Cache at most two ERP scenes within 1 GiB total, keyed by preset. The prior session stops and drains before the next model load. Speculative media work pauses during SHARP and resumes on dismissal. The model unloads before rendering, and ERP removes its crop spool after merging. |
| SHARP enabled → swipe, compare, pause or evict | Check the order, promotion, byte and entry limits, privacy invalidation and five unload transitions above. Verify a cache hit skips prediction and baking. Measure tap to visible pixels on hardware against the under-16 ms target. |
| Inline portal → resize or Compare Apple | `RealityView.update` fits the rounded aperture to current `GeometryReader3D` bounds. Only the requesting pane shows the inline controls. Apple comparison shows the same photo in the same window without changing Settings or enabling Apple lookahead. Show SHARP returns to the baked portal; Original releases it and restores the mono photo. |
| ERP ImmersiveSpace → adjust placement or compare | Only the requesting pane offers controls. Keep Scale, Distance, Recenter, Reset, Compare Apple and Close in the floating bar. Check that leaning gives parallax. Only opening, Recenter and Reset sample the head position and yaw. Reset also restores 1× scale and zero distance. Show Original returns to mono and releases the comparison scene. |
| SHARP generation or presentation → navigation, removal, unlink or access loss | Cancel stale work and dismiss stale scenes. Remove affected cached files on removal, unlink or access loss. |
| Pending Move/Delete → success/failure, source playlist changes | Immediate successor stays prepared; exact item changes; failure restores only that item in every window. |
| Photos ↔ folder or folder ↔ folder | Copy keeps the source. Move retires only an unchanged source after a successful write. Check both directions, collisions and cancellation. |
| Bulk link → reopen → add, edit or remove files | Deduplicate bookmarks, reuse cached metadata and thumbnails, refresh changed entries and drop removed ones. |
| Mixed Photos → sort, filter, search, select → viewer or Move | Preserve the same item IDs in both stores. Show source badges and limit scenes to folder destinations. |
| Folder delete → relaunch → Restore | Keep original bytes and nested paths. Preserve both files on collision and retain unavailable entries. |
| Mixed bin → Delete Permanently or Empty Bin | Frozen IDs only. Cancel changes nothing. Later additions survive. |
| Photos access revoked/limited; external edit/removal | Revoke stale content and cache identity; show a recoverable state; no stale overwrite. |
| Memory warning, budget rejection, generation failure → retry | Respect bounds; transient failures do not suppress valid preparation forever. |
| Larger/smaller ahead/behind settings; window closes | Retentions and pending jobs follow demand; released capacity is usable again. |

At minimum, run sequential and shuffled playlists, 1k and 10k folder files, a large Photos album, mixed image/video items and two windows. Compare exact before/after record and Photos ID sets for mutations. Measure action handling, first visible frame and later frame gaps separately while jobs are delayed. Record warm/cold classification, source revision, fixtures, tested transitions, failures, cache/memory limits and hardware gaps. Missing coverage is unknown, never green.

## Release checklist

- Run `python3 tests/run_core_checks.py` through the shared compute queue and the relevant native build on the final integrated revision.
- Run the generated simulator transitions, including viewer RPA, for app changes. Shut down the owned simulator afterward.
- Review the four requirements above, with a result and evidence for each. An untested path or known failure must be visible in the handoff.
- Check that tests fail for the regression they guard, cover failure/cancel/access loss and verify IDs rather than counts alone.
- Check logs and fixtures for privacy. Never inspect the owner's headset without permission for that occasion.
- Keep headset-only appearance checks distinct: spatial scenes and dual-view comfort require Gershoma's headset test.

## Dual-view calibration

This is a requested feature, separate from the four core rules. Provide saved yaw and pitch controls with degree values and Reset so Gershoma can tune inward angle and tilt for spatial images, scenes and videos. Use the same transform for native media and its backing. Simulator tests can check settings and transforms; they cannot establish spatial-scene appearance or comfort.
