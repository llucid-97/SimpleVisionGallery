import XCTest

@MainActor final class ViewerTests: XCTestCase {
    let run = "RPA_RUN_ID"
    let app = XCUIApplication()
    var layout = ""

    func checkpoint(_ name: String) throws {
        // XCUI's screen can be black on visionOS. Hold the UI for the compositor capture.
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("\(run).frame")
        try "\(layout)-\(name)".write(to: marker, atomically: true, encoding: .utf8)
        let deadline = Date().addingTimeInterval(60)
        while FileManager.default.fileExists(atPath: marker.path) && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "Missing simulator screenshot: \(name)")
    }

    func ready(_ element: XCUIElement) {
        XCTAssertTrue(element.exists || element.waitForExistence(timeout: 12), app.debugDescription)
        XCTAssertTrue(element.isHittable || element.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
    }

    func button(_ id: String) -> XCUIElement {
        app.buttons.matching(identifier: id).firstMatch
    }

    func tapAlert(_ label: String) {
        let control = app.alerts.firstMatch.buttons[label]
        ready(control)
        control.tap()
    }

    func tap(_ id: String) {
        let control = button(id)
        ready(control)
        control.tap()
    }

    override func setUp() {
        continueAfterFailure = false
    }

    func launch(_ name: String, _ args: [String]) {
        layout = name
        app.launchArguments = args + ["-gallery.loopVideos.v1", "YES", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launchEnvironment["GALLERY_RPA_CASE"] = "\(run)-\(layout)"
        app.launch()
    }

    func testSingleAVKit() throws { try menus("single-avkit", []) }
    func testPairedAVKit() throws { try menus("paired-avkit", ["-pair"]) }
    func testSingleRealityKit() throws { try menus("single-reality", ["-reality"]) }
    func testPairedRealityKit() throws { try menus("paired-reality", ["-pair", "-reality"]) }

    func menus(_ name: String, _ args: [String]) throws {
        launch(name, args)

        ready(button("gallery-viewer-recycle"))
        try checkpoint("baseline")
        tap("gallery-viewer-more")
        ready(button("Shuffle"))
        try checkpoint("more")
        tap("Info")
        ready(button("Done"))
        try checkpoint("info")
        tap("Done")
        tap("Shuffle")
        ready(button("gallery-viewer-move"))
        try checkpoint("after-more")
        tap("gallery-viewer-move")
        ready(button("Cancel"))
        try checkpoint("move")
        let copy = app.switches.firstMatch
        ready(copy)
        copy.tap()
        XCTAssertTrue(app.staticTexts["Copy Item"].waitForExistence(timeout: 4), app.debugDescription)
        tap("Cancel")
        ready(button("gallery-viewer-recycle"))
        try checkpoint("after-move")
        tap("gallery-viewer-recycle")
        ready(app.alerts.firstMatch.buttons["Move to Recycle Bin"])
        try checkpoint("delete")
        tapAlert("Cancel")
        ready(button("gallery-viewer-recycle"))
        try checkpoint("after-delete")
        tap("gallery-viewer-recycle")
        ready(app.alerts.firstMatch.buttons["Move to Recycle Bin"])
        try checkpoint("confirm")
        tapAlert("Move to Recycle Bin")
        ready(button("gallery-viewer-recycle"))
        try checkpoint("after-confirm")
    }

    func testFilesBin() throws { try permanent("files-bin", []) }
    func testPhotosBin() throws { try permanent("photos-bin", ["-photos"]) }

    func permanent(_ name: String, _ args: [String]) throws {
        launch(name, ["-pair", "-reality", "-bin"] + args)
        ready(button("gallery-viewer-recycle"))
        try checkpoint("baseline")
        tap("gallery-viewer-recycle")
        ready(app.alerts.firstMatch.buttons["Delete Permanently"])
        try checkpoint("permanent")
        tapAlert("Cancel")
        ready(button("gallery-viewer-recycle"))
        try checkpoint("after-permanent")
        tap("gallery-viewer-recycle")
        ready(app.alerts.firstMatch.buttons["Delete Permanently"])
        try checkpoint("confirm-permanent")
        tapAlert("Delete Permanently")
        ready(button("gallery-viewer-recycle"))
        try checkpoint("after-confirm")
    }

    func testSharp() throws {
        launch("sharp", ["-pair", "-reality", "-sharp", "-gallery.viewer.experimentalSharpViewer.v1", "YES"])
        let spatial = button("gallery-viewer-spatial")
        ready(spatial)
        try checkpoint("baseline")
        spatial.press(forDuration: 1)
        let normal = "Normal 2D Spatial Scene (SHARP)"
        ready(button(normal))
        try checkpoint("spatial")
        tap(normal)
        XCTAssertTrue(button(normal).waitForNonExistence(timeout: 4))
        ready(button("gallery-sharp-scale"))
        try checkpoint("after-spatial")
        tap("gallery-sharp-scale")
        ready(button("Reset"))
        try checkpoint("scale")
        tap("1.5×")
        XCTAssertEqual(app.sliders.firstMatch.value as? String, "1.5×")
        tap("Reset")
        XCTAssertEqual(app.sliders.firstMatch.value as? String, "1.0×")
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -0.5)).tap()
        XCTAssertTrue(button("Reset").waitForNonExistence(timeout: 5), app.debugDescription)
        try checkpoint("after-scale")
    }

    func testShare() throws {
        launch("photos", ["-pair", "-reality", "-photos"])
        ready(button("gallery-viewer-recycle"))
        try checkpoint("baseline")
        tap("gallery-viewer-more")
        ready(button("Share"))
        try checkpoint("more")
        tap("Share")
        ready(button("header.closeButton"))
        try checkpoint("share")
        tap("header.closeButton")
        ready(button("gallery-viewer-more"))
        try checkpoint("after-share")
    }

    func testCancelShare() throws {
        launch("cancel", ["-pair", "-reality", "-photos", "-slow-share"])
        ready(button("gallery-viewer-recycle"))
        try checkpoint("baseline")
        tap("gallery-viewer-more")
        tap("Share")
        ready(button("Cancel"))
        try checkpoint("preparing")
        tap("Cancel")
        ready(button("OK"))
        try checkpoint("share-error")
        tap("OK")
        ready(button("gallery-viewer-more"))
        try checkpoint("after-share-error")
    }
}
