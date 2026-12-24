// Generated media names and bytes only. No access to a real photo library or gallery store.
import Foundation

@main struct FilesystemAlbumHostTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        let source = root.appendingPathComponent("Source", isDirectory: true)
        let target = root.appendingPathComponent("Target", isDirectory: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        let supported = ["1.JPG", "2.jpeg", "3.png", "4.heic", "5.webp", "6.tiff", "7.tif",
                         "8.mp4", "9.mov", "10.m4v", "11.sharpscene"]
        for name in supported.map({ "nested/" + $0 }) + [
            ".DS_Store", "._junk.jpeg", ".Trash/a.mov", ".hidden/b.webp", "skip.txt", "test.app/hidden.png"
        ] {
            let url = source.appendingPathComponent(name)
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: url)
        }
        try files.createSymbolicLink(at: source.appendingPathComponent("alias.jpg"),
                                     withDestinationURL: source.appendingPathComponent("nested/1.JPG"))
        let store = GalleryFilesystemAlbumService(root: root)
        let initial = try await store.albums()
        precondition(initial.count == 1 && initial[0].isBuiltInPreCooked && initial[0].isAvailable)
        let bulk = try await store.addFolders([source, target, source])
        let afterBulkImport = try await store.albums()
        precondition(bulk.count == 2 && afterBulkImport.count == 3,
                     "Bulk folder imports should add distinct folders and deduplicate repeated selections")
        let a = bulk.first { $0.name == source.lastPathComponent }!
        let b = bulk.first { $0.name == target.lastPathComponent }!
        let duplicates = try await store.addFolders([source, target])
        precondition(duplicates.isEmpty && bulk.allSatisfy { $0.bookmarkData != nil })

        try await checkBatchImport(in: root)

        // Parent and child links remain separate albums, while aliases of the
        // same root are rejected and media visible through both roots is shown
        // once in Photos. Changes through either album clear every overlapping
        // in-memory and persisted index.
        let overlapParent = root.appendingPathComponent("Overlap Parent", isDirectory: true)
        let overlapChild = overlapParent.appendingPathComponent("Nested", isDirectory: true)
        let overlapDestination = root.appendingPathComponent("Overlap Destination", isDirectory: true)
        try files.createDirectory(at: overlapChild, withIntermediateDirectories: true)
        try files.createDirectory(at: overlapDestination, withIntermediateDirectories: true)
        for (url, bytes) in [
            (overlapChild.appendingPathComponent("common.jpg"), "shared photo"),
            (overlapChild.appendingPathComponent("remove.mov"), "shared video"),
            (overlapParent.appendingPathComponent("parent-only.png"), "parent photo")
        ] {
            try Data(bytes.utf8).write(to: url)
        }
        let overlapAlias = root.appendingPathComponent("Overlap Alias", isDirectory: true)
        try files.createSymbolicLink(at: overlapAlias, withDestinationURL: overlapParent)
        let overlapAlbums = try await store.addFolders([overlapParent, overlapChild, overlapAlias, overlapParent])
        precondition(overlapAlbums.count == 2, "Nested albums must remain distinct while exact and symlink aliases deduplicate")
        let overlapParentAlbum = overlapAlbums.first { $0.lastKnownPathHint == overlapParent.path }!
        let overlapChildAlbum = overlapAlbums.first { $0.lastKnownPathHint == overlapChild.path }!
        let exactAliasImport = try await store.addFolders([overlapParent, overlapAlias])
        precondition(exactAliasImport.isEmpty, "Reimporting the same canonical folder should be deduplicated")
        let overlapParentRecords = try await store.records(in: overlapParentAlbum.id)
        let overlapChildRecords = try await store.records(in: overlapChildAlbum.id)
        precondition(overlapParentRecords.count == 3 && overlapChildRecords.count == 2,
                     "The parent and child album should each retain their own complete index")
        let unifiedOverlap = GalleryUnifiedOrder.uniqueFiles([overlapParentRecords, overlapChildRecords])
        precondition(unifiedOverlap.count == 3, "Unified Photos should show each physical file once across nested folders")
        let commonParent = overlapParentRecords.first { $0.filename == "common.jpg" }!
        let commonChild = overlapChildRecords.first { $0.filename == "common.jpg" }!
        let commonIdentity = GalleryFileIdentity(commonParent.fileURL)
        precondition(commonIdentity == GalleryFileIdentity(commonChild.fileURL), "Nested records should identify the same underlying file")
        precondition(unifiedOverlap.first { GalleryFileIdentity($0.fileURL) == commonIdentity }?.albumID == overlapChildAlbum.id,
                     "Overlapping files should prefer the most-specific linked folder")
        let reversed = GalleryUnifiedOrder.uniqueFiles([overlapChildRecords, overlapParentRecords])
        precondition(Set(reversed.map(\.id)) == Set(unifiedOverlap.map(\.id)))
        var withoutResourceID = commonParent
        withoutResourceID.fileIdentity = GalleryFileIdentity(path: commonIdentity.path, values: nil)
        precondition(GalleryUnifiedOrder.uniqueFiles([[withoutResourceID], [commonChild]]) == [commonChild])
        let destinationAlbum = try await store.addFolders([overlapDestination]).first!
        _ = try await store.copy(commonChild, to: destinationAlbum.id, move: true)
        for album in [overlapParentAlbum, overlapChildAlbum] {
            let records = await store.cachedRecords(in: album.id)
            precondition(!records.contains { $0.filename == "common.jpg" },
                         "Moving a file must immediately clear every overlapping memory index")
        }
        let afterOverlappingMove = GalleryFilesystemAlbumService(root: root)
        for album in [overlapParentAlbum, overlapChildAlbum] {
            let records = await afterOverlappingMove.cachedRecords(in: album.id)
            precondition(!records.contains { $0.filename == "common.jpg" },
                         "Moving a file must clear every overlapping persistent index")
        }
        let deleteFromParent = overlapParentRecords.first { $0.filename == "remove.mov" }!
        _ = try await store.moveToRecycleBin(deleteFromParent)
        for album in [overlapParentAlbum, overlapChildAlbum] {
            let records = await store.cachedRecords(in: album.id)
            precondition(!records.contains { $0.filename == "remove.mov" },
                         "Recycle Bin deletion must immediately clear every overlapping memory index")
        }
        let afterOverlappingDelete = GalleryFilesystemAlbumService(root: root)
        for album in [overlapParentAlbum, overlapChildAlbum] {
            let records = await afterOverlappingDelete.cachedRecords(in: album.id)
            precondition(!records.contains { $0.filename == "remove.mov" },
                         "Recycle Bin deletion must clear every overlapping persistent index")
        }
        let deletedOverlap = try await afterOverlappingDelete.binRecords().first { $0.filename == "remove.mov" }!
        try await afterOverlappingDelete.restore(deletedOverlap)
        let restoredParentIndex = try await afterOverlappingDelete.records(in: overlapParentAlbum.id)
        let restoredChildIndex = try await afterOverlappingDelete.records(in: overlapChildAlbum.id)
        precondition(restoredParentIndex.contains { $0.filename == "remove.mov" } &&
                     restoredChildIndex.contains { $0.filename == "remove.mov" },
                     "Restoring a nested item should refresh every overlapping folder index")
        precondition(GalleryUnifiedOrder.uniqueFiles([restoredParentIndex, restoredChildIndex]).count == 2,
                     "Unified Photos should still deduplicate the restored overlapping file")

        // Exercise different canonical paths with the same resource ID.
        let sharedSceneURL = overlapChild.appendingPathComponent("scene.sharpscene")
        let secondLink = overlapParent.appendingPathComponent("second.sharpscene")
        try Data("shared scene".utf8).write(to: sharedSceneURL)
        try files.linkItem(at: sharedSceneURL, to: secondLink)
        let parentScenes = try await store.records(in: overlapParentAlbum.id).filter { $0.filename.hasSuffix(".sharpscene") }
        let childScenes = try await store.records(in: overlapChildAlbum.id).filter { $0.filename.hasSuffix(".sharpscene") }
        precondition(parentScenes.count == 2 && childScenes.count == 1)
        precondition(GalleryUnifiedOrder.uniqueFiles([parentScenes, childScenes]).count == 1)
        // Retire through a fresh service before it loads either index.
        let coldStore = GalleryFilesystemAlbumService(root: root)
        _ = try await coldStore.copy(childScenes[0], to: destinationAlbum.id, move: true)
        let coldRestart = GalleryFilesystemAlbumService(root: root)
        for album in [overlapParentAlbum, overlapChildAlbum] {
            let cached = await coldRestart.cachedRecords(in: album.id)
            precondition(!cached.contains { $0.filename == "scene.sharpscene" })
            precondition(cached.contains { $0.filename == "second.sharpscene" } == (album.id == overlapParentAlbum.id))
        }

        let nested = try await store.createSubfolder(named: "Created by Gallery", in: a.id)
        precondition(nested.deletingLastPathComponent().standardizedFileURL == source.standardizedFileURL)
        precondition(files.fileExists(atPath: nested.path))
        for invalid in ["", "..", ".hidden", "../escape", "nested/escape", "nested\\escape"] {
            do {
                _ = try await store.createSubfolder(named: invalid, in: a.id)
                preconditionFailure("Unsafe subfolder name was accepted: \(invalid)")
            } catch { }
        }
        do {
            _ = try await store.createSubfolder(named: "Created by Gallery", in: a.id)
            preconditionFailure("An existing subfolder was overwritten")
        } catch { }
        let items = try await store.records(in: a.id)
        precondition(items.count == supported.count && Set(items.map(\.filename)) == Set(supported), "Indexed files \(items.map(\.relativePath))")
        precondition(items.filter { $0.mediaKind == .video }.count == 3)
        let indexURL = root.appendingPathComponent("FilesystemAlbumIndexes/\(a.id.uuidString).v2.json")
        let indexJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as! [[String: Any]]
        precondition(indexJSON.allSatisfy { $0["albumBookmarkData"] == nil || $0["albumBookmarkData"] is NSNull },
                     "Persistent index duplicated security-scoped bookmarks per media item")
        // Non-contiguous PhotoKit indexes and folder offsets must survive a
        // mixed sort and a subsequent removal without retargeting either store.
        let order = GalleryUnifiedOrder.sorted(photos: [7, 2], folders: ["B", "D"],
            photoKey: { $0 == 7 ? "C" : "A" }, precedes: <)
        precondition(order == [2, ~0, 7, ~1])
        let (remainingFiles, remapped) = GalleryUnifiedOrder.removing([items[0].id],
            from: Array(items.prefix(2)), order: order)
        precondition(remapped == [2, 7, ~0] && remainingFiles.first?.id == items[1].id)
        let reverse = GalleryUnifiedOrder.sorted(photos: [7, 2], folders: [5, 9],
            photoKey: { $0 }, precedes: >)
        precondition(reverse == [~1, 7, ~0, 2])
        let scene = items.first { $0.mediaKind == .sharpScene }!
        let reopened = GalleryFilesystemAlbumService(root: root)
        let diskCache = await reopened.cachedRecords(in: a.id)
        precondition(Set(diskCache.map(\.id)) == Set(items.map(\.id)), "Persistent folder metadata index was not reused")
        let restored = try await reopened.albums()
        precondition(restored.contains { $0.id == a.id && $0.bookmarkData != nil && $0.isAvailable })
        let reindexed = try await reopened.records(in: a.id)
        precondition(Set(reindexed.map(\.id)) == Set(items.map(\.id)))
        let addedFile = source.appendingPathComponent("nested/after-index.png")
        try Data("incremental addition".utf8).write(to: addedFile)
        let reconciled = try await reopened.records(in: a.id)
        precondition(reconciled.contains { $0.relativePath == "nested/after-index.png" },
                     "Folder index did not reconcile an added file")
        let updatedDiskCache = await reopened.cachedRecords(in: a.id)
        precondition(updatedDiskCache.contains { $0.relativePath == "nested/after-index.png" },
                     "Reconciled folder index was not persisted")
        try Data("replacement with a different length".utf8).write(to: addedFile, options: .atomic)
        let changedIndex = try await reopened.records(in: a.id)
        precondition(changedIndex.first { $0.filename == "after-index.png" }?.fileSize == 35)
        try files.removeItem(at: addedFile)
        let pruned = try await reopened.records(in: a.id)
        precondition(Set(pruned.map(\.id)) == Set(items.map(\.id)))
        let orderedAlbums = ["Trip 10", "Archive", "Trip 2"].sorted(by: GalleryUnifiedOrder.albumPrecedes)
        precondition(orderedAlbums == ["Archive", "Trip 2", "Trip 10"])
        typealias Policy = GalleryFilesystemTransferPolicy
        let stores: [Policy.Store] = [.photos, .filesystem]
        for from in stores {
            for to in stores {
                precondition(Policy.allows(.photo, from: from, to: to))
                precondition(Policy.allows(.video, from: from, to: to))
                precondition(Policy.allows(.sharpScene, from: from, to: to) == (from == .filesystem && to == .filesystem))
            }
        }
        let cachedPreview = items.first { $0.mediaKind == .photo }!
        let previewKey = GalleryFilesystemThumbnailDiskStore.key(for: cachedPreview)
        let previewBytes = Data("generated preview cache payload".utf8)
        GalleryFilesystemThumbnailDiskStore.store(previewBytes, key: previewKey, root: root)
        precondition(GalleryFilesystemThumbnailDiskStore.load(key: previewKey, root: root) == previewBytes,
                     "Folder preview disk cache missed a saved entry")
        var replacedPreview = cachedPreview
        replacedPreview.fileSize += 1
        precondition(GalleryFilesystemThumbnailDiskStore.key(for: replacedPreview) != previewKey,
                     "Changing file size did not invalidate its preview identity")
        replacedPreview = cachedPreview
        replacedPreview.modificationDate.addTimeInterval(1)
        precondition(GalleryFilesystemThumbnailDiskStore.key(for: replacedPreview) != previewKey,
                     "Changing file modification time did not invalidate its preview identity")
        replacedPreview = cachedPreview
        replacedPreview.relativePath = "RecycleBin/\(UUID().uuidString)/\(cachedPreview.filename)"
        replacedPreview.fileURL = root.appendingPathComponent(replacedPreview.relativePath)
        precondition(GalleryFilesystemThumbnailDiskStore.key(for: replacedPreview) != previewKey,
                     "A recycle-bin preview reused the source folder cache identity")
        GalleryFilesystemThumbnailDiskStore.invalidate(albumID: cachedPreview.albumID, root: root)
        precondition(GalleryFilesystemThumbnailDiskStore.load(key: previewKey, root: root) == nil,
                     "Removing an album did not invalidate its disk previews")
        let first = try await reopened.copy(scene, to: b.id, move: false)
        let bytes = try Data(contentsOf: scene.fileURL)
        let second = try await reopened.copy(scene, to: b.id, move: true)
        let copies = try [first, second].map { try Data(contentsOf: $0) }
        precondition(first != second && copies == [bytes, bytes] && !files.fileExists(atPath: scene.fileURL.path))
        let cacheAfterMove = await reopened.cachedRecords(in: a.id)
        precondition(!cacheAfterMove.contains { $0.id == scene.id }, "A moved source remained in the folder cache")
        let afterMove = await reopened.cachedRecords(in: a.id)
        precondition(!afterMove.contains { $0.id == scene.id },
                     "A moved source remained in the in-memory folder cache")
        let imported = try await reopened.importScene(first)
        precondition(imported.deletingLastPathComponent().lastPathComponent == "PreCookedScenes")
        let stale = items.first { $0.mediaKind == .photo }!
        let replacementBytes = Data("replacement contents at the same path".utf8)
        try replacementBytes.write(to: stale.fileURL, options: .atomic)
        do {
            try await reopened.delete(stale)
            preconditionFailure("A replaced file was deleted")
        } catch { }
        let kept = try Data(contentsOf: stale.fileURL)
        precondition(kept == replacementBytes)
        do {
            _ = try await reopened.copy(stale, to: UUID(), move: true)
            preconditionFailure("A missing destination succeeded")
        } catch { }
        precondition(files.fileExists(atPath: stale.fileURL.path))
        let binCandidate = try await reopened.records(in: a.id).first { $0.filename == "1.JPG" }!
        let originalBytes = try Data(contentsOf: binCandidate.fileURL)
        try await reopened.delete(binCandidate)
        let restarted = GalleryFilesystemAlbumService(root: root)
        let binned = try await restarted.binRecords().first { $0.filename == binCandidate.filename }!
        let protectedBytes = try Data(contentsOf: binned.fileURL)
        precondition(protectedBytes == originalBytes && binned.fileURL.path.contains("/RecycleBin/"))
        precondition(!files.fileExists(atPath: binCandidate.fileURL.path))
        var folderBin = try await reopened.binRecords()
        precondition(folderBin.contains { $0.id == binned.id })
        try Data("new file at original path".utf8).write(to: binCandidate.fileURL)
        try await reopened.restore(binned)
        let collisionRestore = source.appendingPathComponent("nested/1 (2).JPG")
        precondition(files.fileExists(atPath: collisionRestore.path), "Restore should preserve both colliding files")
        let permanentCandidate = try await reopened.records(in: a.id).first { $0.filename == "2.jpeg" }!
        let permanentlyBinned = try await reopened.moveToRecycleBin(permanentCandidate)
        let unrelated = permanentlyBinned.fileURL.deletingLastPathComponent().appendingPathComponent("notes.txt")
        try Data("keep".utf8).write(to: unrelated)
        try await reopened.deletePermanently(permanentlyBinned)
        precondition(files.fileExists(atPath: unrelated.path))
        folderBin = try await reopened.binRecords()
        precondition(!folderBin.contains { $0.id == permanentlyBinned.id })
        let unavailableCandidate = try await reopened.records(in: a.id).first { $0.filename == "3.png" }!
        let unavailableBinned = try await reopened.moveToRecycleBin(unavailableCandidate)
        try files.removeItem(at: source)
        do {
            try await reopened.restore(unavailableBinned)
            preconditionFailure("Restore into an unavailable folder succeeded")
        } catch { }
        folderBin = try await reopened.binRecords()
        precondition(folderBin.contains { $0.id == unavailableBinned.id })
        try await reopened.emptyFolderRecycleBin()
        folderBin = try await reopened.binRecords()
        precondition(folderBin.isEmpty)
        let offline = try await reopened.albums()
        precondition(offline.contains { $0.id == a.id && !$0.isAvailable })
        let replacement = root.appendingPathComponent("Replacement", isDirectory: true)
        try files.createDirectory(at: replacement, withIntermediateDirectories: true)
        try await reopened.relink(a.id, to: replacement)
        let relinkedCache = await reopened.cachedRecords(in: a.id)
        precondition(relinkedCache.isEmpty)
        let online = try await GalleryFilesystemAlbumService(root: root).albums()
        precondition(online.contains { $0.id == a.id && $0.isAvailable && $0.dateAdded == a.dateAdded })
        do {
            try await reopened.delete(stale)
            preconditionFailure("An old record survived relinking")
        } catch { }
        let sceneCopy = try await reopened.records(in: b.id).first { $0.fileURL.lastPathComponent == second.lastPathComponent }!
        let deletedScene = try await reopened.moveToRecycleBin(sceneCopy)
        try await reopened.removeAlbum(b.id)
        do {
            try await reopened.restore(deletedScene)
            preconditionFailure("An unlinked folder was restored")
        } catch GalleryFilesystemError.missingAlbum { }
        let unlinkedBytes = try Data(contentsOf: deletedScene.fileURL)
        precondition(unlinkedBytes == bytes)
        try await reopened.deletePermanently(deletedScene)
        let remaining = try await reopened.albums()
        precondition(!remaining.contains { $0.id == b.id } && files.fileExists(atPath: first.path))
        print("PASS: bulk bookmarks, mixed ordering, persistent indexes, thumbnails, transfers, restore and purge")
    }

    private static func checkBatchImport(in root: URL) async throws {
        let files = FileManager.default
        // A parent bookmark can back several separately linked child albums.
        // Importing a child through the parent deduplicates a direct bookmark
        // to the same location, while each remaining sibling keeps its link.
        let batchRoot = root.appendingPathComponent("Batch Test Store", isDirectory: true)
        try files.createDirectory(at: batchRoot, withIntermediateDirectories: true)
        let batchStore = GalleryFilesystemAlbumService(root: batchRoot)
        let batchParent = root.appendingPathComponent("Batch Parent", isDirectory: true)
        let batchOne = batchParent.appendingPathComponent("One", isDirectory: true)
        let batchTwo = batchParent.appendingPathComponent("Two", isDirectory: true)
        let batchThree = batchParent.appendingPathComponent("Three", isDirectory: true)
        let batchHidden = batchParent.appendingPathComponent(".Hidden", isDirectory: true)
        try files.createDirectory(at: batchOne, withIntermediateDirectories: true)
        try files.createDirectory(at: batchTwo, withIntermediateDirectories: true)
        try files.createDirectory(at: batchThree, withIntermediateDirectories: true)
        try files.createDirectory(at: batchHidden, withIntermediateDirectories: true)
        try Data("one photo".utf8).write(to: batchOne.appendingPathComponent("one.jpg"))
        try Data("two movie".utf8).write(to: batchTwo.appendingPathComponent("two.mov"))
        try Data("root photo".utf8).write(to: batchParent.appendingPathComponent("root.png"))
        let batchOneAlbum = try await batchStore.addFolders([batchOne]).first!
        try files.createDirectory(at: batchParent.appendingPathComponent("Skip.app"), withIntermediateDirectories: false)
        try files.createSymbolicLink(at: batchParent.appendingPathComponent("Alias"), withDestinationURL: batchOne)
        let leaf = try await batchStore.inspectFolder(batchTwo)
        precondition(leaf.children.isEmpty && !leaf.root.alreadyLinked)
        let batchPlan = try await batchStore.inspectFolder(batchParent)
        precondition(Set(batchPlan.children.map(\.name)) == ["One", "Two", "Three"],
                     "The batch picker should omit hidden immediate folders")
        precondition(batchPlan.children.first { $0.name == "One" }?.alreadyLinked == true,
                     "The batch list should mark a folder already linked by a direct bookmark")
        let batchAdded = try await batchStore.addFolders(batchPlan, selected: Set(["One", "Two", "Three"]), includeRoot: true)
        precondition(batchAdded.count == 3, "Batch import should skip an already-linked direct child")
        let batchTwoAlbum = batchAdded.first { $0.name == "Two" }!
        let batchThreeAlbum = batchAdded.first { $0.name == "Three" }!
        let batchRootAlbum = batchAdded.first { $0.name == batchParent.lastPathComponent }!
        precondition(batchTwoAlbum.bookmarkData == batchRootAlbum.bookmarkData &&
                     batchThreeAlbum.bookmarkData == batchRootAlbum.bookmarkData,
                     "Sibling albums should share the selected parent bookmark")
        let batchRestart = GalleryFilesystemAlbumService(root: batchRoot)
        let persistedBatch = try await batchRestart.albums()
        precondition(persistedBatch.first { $0.id == batchOneAlbum.id }?.relativeSubpath == nil &&
                     persistedBatch.first { $0.id == batchTwoAlbum.id }?.relativeSubpath == "Two" &&
                     persistedBatch.first { $0.id == batchThreeAlbum.id }?.relativeSubpath == "Three",
                     "Child subpaths should persist across service reload")
        let repeatedPlan = try await batchRestart.inspectFolder(batchParent)
        precondition(repeatedPlan.root.alreadyLinked && repeatedPlan.children.allSatisfy(\.alreadyLinked))
        let repeated = try await batchRestart.addFolders(batchPlan, selected: ["Two"], includeRoot: true)
        let directDuplicate = try await batchRestart.addFolders([batchTwo])
        precondition(repeated.isEmpty && directDuplicate.isEmpty)
        let nested = try await batchRestart.createSubfolder(named: "Nested", in: batchTwoAlbum.id)
        let count = try await batchRestart.subfolderCount(in: repeatedPlan, child: "Two")
        precondition(count == 1 && nested.deletingLastPathComponent().standardizedFileURL == batchTwo.standardizedFileURL)
        let childRecord = try await batchRestart.records(in: batchTwoAlbum.id).first!
        precondition(childRecord.albumBookmarkData == batchRootAlbum.bookmarkData &&
                     childRecord.albumRelativeSubpath == "Two")
        let childLease = try childRecord.lease()
        precondition(childLease.url.standardizedFileURL == batchTwo.appendingPathComponent("two.mov").standardizedFileURL)
        let cachedStore = GalleryFilesystemAlbumService(root: batchRoot)
        let cached = await cachedStore.cachedRecords(in: batchTwoAlbum.id)
        let cachedLease = try cached.first!.lease()
        precondition(cachedLease.url == childLease.url)
        let copiedBatchMedia = try await batchRestart.copy(childRecord, to: batchThreeAlbum.id, move: false)
        precondition(files.fileExists(atPath: copiedBatchMedia.path))
        let movedBatchMedia = try await batchRestart.copy(childRecord, to: batchThreeAlbum.id, move: true)
        precondition(files.fileExists(atPath: movedBatchMedia.path) && !files.fileExists(atPath: childRecord.fileURL.path))
        let batchBinCandidate = try await batchRestart.records(in: batchThreeAlbum.id).first { $0.filename == "two.mov" }!
        let batchDeleted = try await batchRestart.moveToRecycleBin(batchBinCandidate)
        precondition(!files.fileExists(atPath: batchBinCandidate.fileURL.path))
        try await batchRestart.restore(batchDeleted)
        precondition(files.fileExists(atPath: batchBinCandidate.fileURL.path))
        try await batchRestart.removeAlbum(batchTwoAlbum.id)
        let siblingsAfterUnlink = try await batchRestart.albums()
        precondition(siblingsAfterUnlink.contains { $0.id == batchThreeAlbum.id && $0.isAvailable },
                     "Unlinking one child must preserve its sibling")
        precondition(files.fileExists(atPath: nested.path))
        try files.removeItem(at: batchThree)
        try files.createSymbolicLink(at: batchThree, withDestinationURL: batchOne)
        let swapped = try await batchRestart.albums().first { $0.id == batchThreeAlbum.id }!
        precondition(!swapped.isAvailable && (try? batchBinCandidate.lease()) == nil)
        try files.removeItem(at: batchThree)
        let missingChild = try await batchRestart.albums().first { $0.id == batchThreeAlbum.id }!
        precondition(!missingChild.isAvailable, "A removed child folder should become unavailable")
        let batchReplacement = root.appendingPathComponent("Batch Replacement", isDirectory: true)
        try files.createDirectory(at: batchReplacement, withIntermediateDirectories: true)
        try await batchRestart.relink(batchThreeAlbum.id, to: batchReplacement)
        let relinkedBatch = try await batchRestart.albums().first { $0.id == batchThreeAlbum.id }!
        precondition(relinkedBatch.isAvailable && relinkedBatch.relativeSubpath == nil &&
                     relinkedBatch.bookmarkData != batchRootAlbum.bookmarkData,
                     "Relinking a child should replace its parent bookmark and clear its subpath")

        let childOnlyStore = GalleryFilesystemAlbumService(root: root.appendingPathComponent("ChildOnly"))
        let childOnlyPlan = try await childOnlyStore.inspectFolder(batchParent)
        let childrenOnly = try await childOnlyStore.addFolders(childOnlyPlan, selected: ["One", "Two"], includeRoot: false)
        precondition(Set(childrenOnly.compactMap(\.relativeSubpath)) == ["One", "Two"] && childrenOnly.count == 2)

        // Regression: /var vs /private/var symlink mismatch must never chop PreCookedScenes into dScenes/
        let symlinkRoot = root.appendingPathComponent("PrivateSim", isDirectory: true)
        let realScenes = symlinkRoot.appendingPathComponent("private/var/mobile/Documents/PreCookedScenes", isDirectory: true)
        try files.createDirectory(at: realScenes, withIntermediateDirectories: true)
        let sceneFile = realScenes.appendingPathComponent("01_small_cathedral_erp180_4k.sharpscene")
        try Data("scene".utf8).write(to: sceneFile)
        let varLink = symlinkRoot.appendingPathComponent("var", isDirectory: true)
        try files.createSymbolicLink(at: varLink, withDestinationURL: symlinkRoot.appendingPathComponent("private/var", isDirectory: true))
        let uncanonicalScenes = varLink.appendingPathComponent("mobile/Documents/PreCookedScenes", isDirectory: true)
        let rel = GalleryFilesystemAlbumService.relativePath(of: sceneFile, under: uncanonicalScenes)
        precondition(rel == "01_small_cathedral_erp180_4k.sharpscene", "Expected exact filename, got \(String(describing: rel))")
        let symlinkStoreRoot = root.appendingPathComponent("SymlinkStore", isDirectory: true)
        let symlinkStore = GalleryFilesystemAlbumService(root: symlinkStoreRoot)
        let linkedScenes = try await symlinkStore.addFolders([uncanonicalScenes]).first!
        let scannedScenes = try await symlinkStore.records(in: linkedScenes.id)
        precondition(scannedScenes.count == 1 && scannedScenes[0].relativePath == "01_small_cathedral_erp180_4k.sharpscene",
                     "Symlinked root scan corrupted relativePath: \(scannedScenes.map(\.relativePath))")
        let sceneLease = try scannedScenes[0].lease()
        precondition(files.fileExists(atPath: sceneLease.url.path))
        // Legacy v1 index with corrupted dScenes/ path is dropped and self-healed on reload.
        let indexDir = symlinkStoreRoot.appendingPathComponent("FilesystemAlbumIndexes", isDirectory: true)
        let v2Index = indexDir.appendingPathComponent("\(linkedScenes.id.uuidString).v2.json")
        let legacyIndex = indexDir.appendingPathComponent("\(linkedScenes.id.uuidString).json")
        try files.removeItem(at: v2Index)
        var corrupted = scannedScenes[0]
        corrupted.relativePath = "dScenes/01_small_cathedral_erp180_4k.sharpscene"
        try JSONEncoder().encode([corrupted]).write(to: legacyIndex, options: .atomic)
        let healedStore = GalleryFilesystemAlbumService(root: symlinkStoreRoot)
        let cachedHealed = await healedStore.cachedRecords(in: linkedScenes.id)
        precondition(cachedHealed.isEmpty && !files.fileExists(atPath: legacyIndex.path),
                     "Legacy v1 index must be ignored and deleted")
        let rescannedHealed = try await healedStore.records(in: linkedScenes.id)
        precondition(rescannedHealed.count == 1 && rescannedHealed[0].relativePath == "01_small_cathedral_erp180_4k.sharpscene" &&
                     files.fileExists(atPath: v2Index.path))
    }
}
