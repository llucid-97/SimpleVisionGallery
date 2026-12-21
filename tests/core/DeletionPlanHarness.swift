import Foundation
@main struct Test {
    static func main() {
        let photo = GalleryDeletionCandidate(localIdentifier: "generated-photo", mediaKind: .photo)
        let video = GalleryDeletionCandidate(localIdentifier: "generated-video", mediaKind: .video)
        precondition(GalleryDeletionPlan(candidates: []) == nil)
        precondition(GalleryDeletionPlan(candidates: [photo, photo]) == nil)
        let plan = GalleryDeletionPlan(candidates: [photo, video],
                                       sourceAlbumID: "bin", photosBinID: "bin")!
        precondition(plan.totalCount == 2 && plan.photoCount == 1 && plan.videoCount == 1)
        precondition(plan.localIdentifiers == ["generated-photo", "generated-video"])
        precondition(plan.matchesLiveCandidates([photo, video]))
        precondition(!plan.matchesLiveCandidates([]))
        var authority = GalleryDeletionReviewAuthority()
        authority.issue(plan)
        authority.invalidate()
        precondition(!authority.consume(plan))
        authority.issue(plan)
        precondition(authority.consume(plan))
        precondition(!authority.consume(plan))
        print("PASS: frozen IDs, counts, cancellation, duplicate/replay")
    }
}
