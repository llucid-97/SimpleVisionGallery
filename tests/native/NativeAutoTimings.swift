// Target audience: agents. Generated media only; timings do not prove headset rendering.
import Foundation
import AVFoundation
import Photos
import SwiftUI
import QuartzCore

@MainActor final class WeakViewerMedia {
    weak var value: GalleryViewerMedia?
    init(_ value: GalleryViewerMedia) { self.value=value }
}
/// Records preparation milestones so a retained hit can be separated from rendering delay.
@MainActor final class CoreTrace {
    static let shared = CoreTrace()
    var viewers:[UUID:WeakViewerMedia] = [:]
    func register(session:UUID,media:GalleryViewerMedia) { viewers[session]=WeakViewerMedia(media) }
    func unregister(session:UUID) { viewers.removeValue(forKey:session) }
    func hasRetained(session:UUID,key:String) -> Bool { viewers[session]?.value?.proofHasPrefetched(key) == true }
    var prefetched: Set<String> = []
    var entries: [String: Double] = [:]
    var taskStarts: [String: Double] = [:]
    var cancelDurations: [String: Double] = [:]
    var entityDurations: [String: Double] = [:]
    var starts: [String: (Double,String)] = [:]
    var finishes: [String: (Double,Bool)] = [:]
    func didEnter(key: String) { entries[key] = CACurrentMediaTime() }
    func didStartTask(key: String) { taskStarts[key] = CACurrentMediaTime() }
    func didCancel(key: String, started: Double) { cancelDurations[key] = CACurrentMediaTime()-started }
    func didSetEntity(key: String, started: Double) { entityDurations[key] = CACurrentMediaTime()-started }
    func didPrefetch(key: String) { prefetched.insert(key) }
    func loadStart(key: String, mode: String) { starts[key] = (CACurrentMediaTime(),mode) }
    func loadEnd(key: String, success: Bool, owner: ObjectIdentifier) { finishes[key] = (CACurrentMediaTime(),success) }
}

/// Runs generated native timing cases and records their frame and readiness evidence.
@MainActor final class NativeAutoTimings {
    static let shared = NativeAutoTimings()
    static let kind = "core-contracts-generated-v1"
    var readySessions = Set<UUID>()
    private var ran = false
    private let state = MeasurementState.shared
    private var rows: [[String: Any]] = []
    private func progress(_ step: String) {
        try? Data(step.utf8).write(to: state.documents.appendingPathComponent("auto-progress.txt"), options: .atomic)
    }
    private func wait(_ step: String, timeout: Int = 60, until predicate: () -> Bool) async throws {
        progress(step)
        let end = ContinuousClock.now + .seconds(timeout)
        while !predicate() && ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(10)) }
        if !predicate() { throw NSError(domain: "CoreContractGenerated", code: 1, userInfo: ["step":step]) }
    }
    func run() async {
        guard !ran else { return }; ran = true
        // Stop on the first failed phase and preserve its fixed step name in the result.
        do {
            state.seedPhotos(); try await wait("seed_photos", timeout: 120, until: { state.status == "PhotosSeeded-1000" })
            try await measurePhotos()
            write(passed: true, failedStep: "")
        } catch { write(passed: false, failedStep: (error as NSError).userInfo["step"] as? String ?? "system") }
    }
    /// Measures the same warm-navigation path for generated PhotoKit assets.
    private func measurePhotos() async throws {
        readySessions.removeAll(); state.openPhotosViewer()
        try await wait("open_photos", until: { state.status == "ViewerOpen-photos-1000" })
        guard let id = state.photoSessionID else { throw NSError(domain:"CoreContractGenerated",code:5,userInfo:["step":"no_photo_session"]) }
        try await wait("render_photos", until: { readySessions.contains(id) })
        guard let session = state.store.session(id), let next = session.nextItem else { throw NSError(domain:"CoreContractGenerated",code:6,userInfo:["step":"no_photo_next"]) }
        let key = next.cacheKey
        let deadline = ContinuousClock.now + .seconds(20)
        while !CoreTrace.shared.hasRetained(session:id,key:key) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let warmed = CoreTrace.shared.hasRetained(session:id,key:key)
        let started = CACurrentMediaTime()
        let probe = DeleteFrameProbe.shared; probe.arm("photos-1000-navigation");probe.beginIfArmed()
        state.store.next(id)
        let returned = CACurrentMediaTime()
        try await wait("navigation_photos", timeout: 30, until: { (CoreTrace.shared.finishes[key]?.0 ?? 0) >= started })
        probe.finish()
        try await wait("frame_photos", until: { probe.result.hasPrefix("photos-1000-navigation=") })
        let start = CoreTrace.shared.starts[key], finish = CoreTrace.shared.finishes[key]
        rows.append(["case":"photos-1000-next", "warmed_before_navigation":warmed, "load_mode":start?.1 ?? "unknown",
                     "ui_call_ms":(returned-started)*1000, "media_ready_ms":((finish?.0 ?? started)-started)*1000,
                     "media_success":finish?.1 ?? false, "frame":probe.result,
                     "action_to_load_ms":((CoreTrace.shared.entries[key] ?? started)-started)*1000,
                     "load_to_task_ms":((CoreTrace.shared.taskStarts[key] ?? started)-(CoreTrace.shared.entries[key] ?? started))*1000,
                     "cancel_current_ms":(CoreTrace.shared.cancelDurations[key] ?? 0)*1000,
                     "set_entity_ms":(CoreTrace.shared.entityDurations[key] ?? 0)*1000,
                     "model_to_first_frame_ms":((probe.proofFirstFrame ?? started)-(finish?.0 ?? started))*1000])
        flushPartial()
        NotificationCenter.default.post(name: Notification.Name("measurement-close-viewers"), object:nil)
    }
    private func flushPartial() {
        if let data = try? JSONSerialization.data(withJSONObject:["rows":rows],options:[.prettyPrinted,.sortedKeys]) {
            try? data.write(to:state.documents.appendingPathComponent("auto-partial.json"),options:.atomic)
        }
    }
    private func write(passed: Bool, failedStep: String) {
        let data: [String:Any] = ["kind":Self.kind,"passed":passed,"failed_step":failedStep,"rows":rows,
                                  "input":"production viewer plus generated media and programmatic actions"]
        if let json = try? JSONSerialization.data(withJSONObject:data,options:[.sortedKeys,.prettyPrinted]) {
            try? json.write(to:state.documents.appendingPathComponent("auto-result.json"),options:.atomic)
        }
        progress(passed ? "partial_or_passed" : "failed")
    }
}
