// Target audience: Gallery maintainers. Inspect the composited simulator display, not the AX tree.
import AppKit
import Vision

let args = CommandLine.arguments
let url = URL(fileURLWithPath: args[1])
let image = try NSBitmapImageRep(data: Data(contentsOf: url))!.cgImage!

func fail(_ message: String) -> Never {
    print("FAIL \(url.lastPathComponent) \(message)")
    exit(1)
}

// The full-screen test chart has vivid colour bars even when AVKit dims playback controls.
func chartPixels() -> [Int] {
    let pixels = CGContext(data: nil, width: 256, height: 144, bitsPerComponent: 8, bytesPerRow: 1024,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    pixels.draw(image, in: CGRect(x: 0, y: 0, width: 256, height: 144))
    let p = pixels.data!.assumingMemoryBound(to: UInt8.self)
    var vivid = [0, 0]
    for y in 40..<107 {
        for x in 60..<196 {
            let i = 4 * (256*y + x)
            if max(p[i], p[i+1], p[i+2]) - min(p[i], p[i+1], p[i+2]) > 136 {
                vivid[x / 128] += 1
            }
        }
    }
    return vivid
}

func labels() throws -> String {
    // Include the window and the two ornaments. Exclude most of the surrounding room.
    let crop = image.cropping(to: CGRect(x: image.width/5, y: image.height/6,
        width: image.width*3/5, height: image.height*5/6))!
    let request = VNRecognizeTextRequest()
    request.minimumTextHeight = 0.005
    request.recognitionLevel = .fast
    request.recognitionLanguages = ["en-US"]
    request.usesLanguageCorrection = false
    try VNImageRequestHandler(cgImage: crop).perform([request])
    return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
}

let chart = chartPixels()
switch args[2] {
case "single":
    if chart.reduce(0, +) < 100 { fail("missing video \(chart)") }
case "paired":
    if chart.contains(where: { $0 < 80 }) { fail("missing media in one or both panes \(chart)") }
case "menu", "preview":
    if args[2] == "menu", chart.reduce(0, +) > 60 { fail("test chart still visible \(chart)") }
    let expected = args.dropFirst(3)
    guard !expected.isEmpty else { fail("no visible labels specified") }
    // Vision sometimes splits one short label into multiple words ("Shuff le").
    // Require all its characters, independent of whitespace and case.
    let read = try labels()
    let joined = read.lowercased().filter { !$0.isWhitespace }
    let missing = expected.filter { !joined.contains($0.lowercased().filter { !$0.isWhitespace }) }
    if !missing.isEmpty { fail("hidden or unreadable controls \(missing), saw \(read)") }
default: fail("unknown frame kind")
}
print("PASS \(url.lastPathComponent) \(chart) \(args.dropFirst(3).joined(separator: ", "))")
