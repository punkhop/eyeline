// Eyeline — shows the other person's video from a Meet, Zoom or FaceTime call
// in a frameless window pinned to the top of the screen, right under the webcam.
//
// It finds the video inside the call window by itself and sizes the window to it.
// Drag: move · Scroll: zoom in by hand · Option-drag: pan · Command-scroll: resize
// Double-click: back to automatic framing
import AppKit
import ScreenCaptureKit
import CoreMedia
import AVFoundation
import CoreImage
import ServiceManagement
import Vision
import Network

// Keep the log small: past 5 MB it moves to Eyeline.old.log at launch.
let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Eyeline.log")
if let size = try? FileManager.default.attributesOfItem(atPath: logURL.path)[.size] as? Int, size > 5_000_000 {
    let old = logURL.deletingLastPathComponent().appendingPathComponent("Eyeline.old.log")
    try? FileManager.default.removeItem(at: old)
    try? FileManager.default.moveItem(at: logURL, to: old)
}

func log(_ msg: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Eyeline.log")
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

// Which call window to show, in priority order. Floating windows (Meet's picture-in-picture,
// Zoom's mini window) win over the main window, since the main one goes blank while they're open.
struct CallApp {
    let key: String
    let label: String
    let matches: (SCWindow) -> Bool
    let autoFrame: Bool       // look for the video tile inside the window
}

let chromeIDs = ["com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary"]

let callApps: [CallApp] = [
    CallApp(key: "zoom", label: "Zoom",
            matches: { $0.owningApplication?.bundleIdentifier == "us.zoom.xos" && ($0.title ?? "").contains("Meeting") },
            autoFrame: true),
    CallApp(key: "facetime", label: "FaceTime",
            matches: { $0.owningApplication?.bundleIdentifier == "com.apple.FaceTime" && $0.frame.height > 200 },
            autoFrame: false),
    CallApp(key: "meet", label: "Google Meet",
            matches: { w in
                guard chromeIDs.contains(w.owningApplication?.bundleIdentifier ?? "") else { return false }
                let t = w.title ?? ""
                if w.windowLayer != 0 && w.frame.height > 150 { return true }   // Meet picture-in-picture
                return t.hasPrefix("Meet - ") || t.hasPrefix("Meet – ")
            },
            autoFrame: true),
]

// Finds the video tile in a snapshot of the call window. Everything the window's background color
// reaches from the window's edges is "outside"; what's left are islands — Chrome's toolbars, the
// buttons, the video tile. The tile is the biggest island that doesn't run edge to edge.
func close(_ a: CGRect, _ b: CGRect) -> Bool {
    abs(a.minX - b.minX) + abs(a.minY - b.minY) + abs(a.width - b.width) + abs(a.height - b.height) < 0.03
}

func findTiles(in image: CGImage) -> [CGRect] {
    let gw = 400, gh = max(100, Int(Double(gw) * Double(image.height) / Double(image.width)))
    var buf = [UInt8](repeating: 0, count: gw * gh * 4)
    guard let ctx = CGContext(data: &buf, width: gw, height: gh, bitsPerComponent: 8, bytesPerRow: gw * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: gw, height: gh))
    // buf row 0 is the top of the image.
    func px(_ i: Int) -> (Int, Int, Int) { (Int(buf[i * 4]), Int(buf[i * 4 + 1]), Int(buf[i * 4 + 2])) }
    let n = gw * gh
    // Floating windows can come with a see-through margin; only the opaque part is the window.
    var opaque = [Bool](repeating: false, count: n)
    var ol = gw, or = -1, ot = gh, ob = -1
    for i in 0..<n where buf[i * 4 + 3] > 200 {
        opaque[i] = true
        let x = i % gw, y = i / gw
        ol = min(ol, x); or = max(or, x); ot = min(ot, y); ob = max(ob, y)
    }
    guard or - ol > 20, ob - ot > 20 else { return [] }
    let ow = or - ol + 1, oh = ob - ot + 1

    // Background = the color down both side edges of the window, below the browser toolbars.
    var rs = [Int](), gs = [Int](), bs = [Int]()
    for x in [ol + 1, or - 1] { for y in (ot + oh * 3 / 10)..<(ot + oh * 9 / 10) where opaque[y * gw + x] {
        let c = px(y * gw + x); rs.append(c.0); gs.append(c.1); bs.append(c.2)
    } }
    guard !rs.isEmpty else { return [] }
    rs.sort(); gs.sort(); bs.sort()
    let bg = (rs[rs.count / 2], gs[gs.count / 2], bs[bs.count / 2])
    var isBg = [Bool](repeating: false, count: n)
    for i in 0..<n {
        let c = px(i)
        isBg[i] = !opaque[i] || abs(c.0 - bg.0) + abs(c.1 - bg.1) + abs(c.2 - bg.2) <= 9
        // The window's own 1-pixel border would join everything that comes near it.
        let x = i % gw, y = i / gw
        if x <= ol + 1 || x >= or - 1 || y >= ob - 1 { isBg[i] = true }
    }

    func neighbors(_ i: Int) -> [Int] {
        let x = i % gw, y = i / gw
        var r = [Int]()
        if x > 0 { r.append(i - 1) }; if x < gw - 1 { r.append(i + 1) }
        if y > 0 { r.append(i - gw) }; if y < gh - 1 { r.append(i + gw) }
        return r
    }

    var outside = [Bool](repeating: false, count: n)
    var queue = [Int]()
    for i in 0..<n {
        let x = i % gw, y = i / gw
        if (x == 0 || y == 0 || x == gw - 1 || y == gh - 1) && isBg[i] { outside[i] = true; queue.append(i) }
    }
    var head = 0
    while head < queue.count {
        let i = queue[head]; head += 1
        for j in neighbors(i) where !outside[j] && isBg[j] { outside[j] = true; queue.append(j) }
    }

    var seen = outside
    var tiles = [(rect: CGRect, score: Double)]()
    for s in 0..<n where !seen[s] {
        var l = s % gw, r = l, t = s / gw, b = t
        queue = [s]; head = 0; seen[s] = true
        while head < queue.count {
            let i = queue[head]; head += 1
            let x = i % gw, y = i / gw
            l = min(l, x); r = max(r, x); t = min(t, y); b = max(b, y)
            for j in neighbors(i) where !seen[j] { seen[j] = true; queue.append(j) }
        }
        let w = r - l + 1, h = b - t + 1
        guard w >= ow / 6, h >= oh / 6 else { continue }   // buttons and badges are smaller than any video
        let aspect = Double(w) / Double(h) * Double(image.width) / Double(gw) * Double(gh) / Double(image.height)
        guard aspect > 0.5, aspect < 3 else { continue }
        let edgeToEdge = l <= ol + 3 && r >= or - 3
        let score = Double(w * h) * (edgeToEdge ? 0.05 : 1)
        let inset = 0.004
        let rect = CGRect(x: Double(l) / Double(gw) + inset, y: Double(t) / Double(gh) + inset,
                          width: Double(w) / Double(gw) - inset * 2, height: Double(h) / Double(gh) - inset * 2)
        tiles.append((rect, score))
    }
    return tiles.sorted { $0.score > $1.score }.map(\.rect)
}

// The tile to show is the other person's: skip any tile whose label is you (your Mac account's name,
// "You") or your own presentation ("You are presenting"). If only your own tile is there, show it.
let ownName: String = {
    let parts = NSFullUserName().lowercased().split(separator: " ")
    guard let first = parts.first else { return "\u{0}" }
    return parts.count > 1 ? "\(first) \(parts[1].prefix(3))" : String(first)
}()

// 0 = someone else, 1 = your own video, 2 = your own presentation.
func whose(_ texts: [String]) -> Int {
    let t = texts.joined(separator: " ").lowercased()
    if t.contains("you are presenting") { return 2 }
    if t.contains(ownName) || t.contains("(you") || texts.contains(where: { $0.lowercased() == "you" }) { return 1 }
    return 0
}

func pickTile(in image: CGImage) -> (tile: CGRect?, debug: [(CGRect, String, Bool)]) {
    let tiles = findTiles(in: image)
    guard !tiles.isEmpty else { return (nil, []) }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: image).perform([req])
    let texts: [(CGPoint, String)] = (req.results ?? []).compactMap { o in
        guard let s = o.topCandidates(1).first?.string else { return nil }
        let b = o.boundingBox
        return (CGPoint(x: b.midX, y: 1 - b.midY), s)   // Vision is bottom-left; tiles are top-left
    }
    // Tiles come biggest first. A tile belongs to whoever is named in its bottom-left corner — that's
    // where Meet and Zoom put the name — so your small self-view inside the client's tile doesn't count.
    let ranked = tiles.map { t -> (CGRect, Int, String) in
        let inside = texts.filter { t.contains($0.0) }
        let corner = inside
            .filter { $0.0.y > t.minY + t.height * 0.8 && $0.0.x < t.minX + t.width * 0.5 }
            .min { hypot($0.0.x - t.minX, $0.0.y - t.maxY) < hypot($1.0.x - t.minX, $1.0.y - t.maxY) }
        let all = inside.map(\.1)
        let rank = all.joined(separator: " ").lowercased().contains("you are presenting") ? 2
                 : corner.map { whose([$0.1]) } ?? 0
        return (t, rank, "label: \(corner?.1 ?? "-") | " + all.joined(separator: " / "))
    }
    let pick = ranked.min { $0.1 < $1.1 }?.0
    return (pick, ranked.map { ($0.0, "rank \($0.1): \($0.2)", $0.1 > 0) })
}

// Debug mode (touch ~/Library/Logs/Eyeline-debug): saves what Eyeline saw and picked.
func saveDebug(_ image: CGImage, _ debug: [(CGRect, String, Bool)], _ pick: CGRect?) {
    let w = CGFloat(image.width), h = CGFloat(image.height)
    let out = NSImage(size: NSSize(width: w, height: h))
    out.lockFocus()
    NSImage(cgImage: image, size: out.size).draw(in: NSRect(x: 0, y: 0, width: w, height: h))
    for (r, text, mine) in debug {
        let rect = NSRect(x: r.minX * w, y: (1 - r.maxY) * h, width: r.width * w, height: r.height * h)
        (r == pick ? NSColor.green : mine ? NSColor.red : NSColor.yellow).setStroke()
        let p = NSBezierPath(rect: rect); p.lineWidth = 3; p.stroke()
        log("tile \(String(format: "%.2f %.2f %.2f %.2f", r.minX, r.minY, r.width, r.height)) mine=\(mine) picked=\(r == pick) text: \(text)")
    }
    out.unlockFocus()
    if let tiff = out.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
        try? png.write(to: URL(fileURLWithPath: "/tmp/eyeline-debug.png"))
        // Keep a numbered copy whenever the picture changes shape or the pick moves.
        let key = "\(image.width)x\(image.height) \(pick.map { String(format: "%.2f %.2f %.2f %.2f", $0.minX, $0.minY, $0.width, $0.height) } ?? "-")"
        if key != lastDebugKey {
            lastDebugKey = key
            debugCount += 1
            try? FileManager.default.createDirectory(atPath: "/tmp/eyeline-debug", withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: String(format: "/tmp/eyeline-debug/%03d.png", debugCount)))
            log("debug \(debugCount): \(key)")
        }
    }
}

var lastDebugKey = ""
var lastCandidates = ""
var debugCount = 0
let debugCI = CIContext()
let debugMode = FileManager.default.fileExists(atPath: NSHomeDirectory() + "/Library/Logs/Eyeline-debug")

final class VideoView: NSView {
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1) { didSet { applyCrop() } }
    var onManualCrop: (() -> Void)?
    var onReset: (() -> Void)?
    var onResize: (() -> Void)?
    private var panStart: NSPoint?
    private var cropAtPanStart = CGRect.zero
    let display = AVSampleBufferDisplayLayer()

    // Your own camera tile ("Show me"), bottom right, about a quarter of the window's width.
    var selfTile: SelfView? {
        didSet {
            oldValue?.preview.removeFromSuperlayer()
            if let t = selfTile { layer?.addSublayer(t.preview) }
            needsLayout = true
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        display.frame = bounds
        if let t = selfTile {
            let w = max(96, (bounds.width * 0.24).rounded()), h = (w / t.aspect).rounded(), inset: CGFloat = 10
            t.preview.frame = CGRect(x: bounds.width - w - inset, y: inset, width: w, height: h)
        }
        CATransaction.commit()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect      // never cut the edges off
        layer?.addSublayer(display)
        layer?.cornerRadius = 12
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]  // round the bottom only
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ sb: CMSampleBuffer) {
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(atts) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(atts, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if display.sampleBufferRenderer.status == .failed { display.sampleBufferRenderer.flush() }
        display.sampleBufferRenderer.enqueue(sb)
    }

    func clear() { display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil) }

    var onCropApplied: ((CGRect) -> Void)?
    private func applyCrop() { onCropApplied?(crop) }

    private func clamp(_ r: CGRect) -> CGRect {
        let w = min(max(r.width, 0.05), 1), h = min(max(r.height, 0.05), 1)
        return CGRect(x: min(max(r.minX, 0), 1 - w), y: min(max(r.minY, 0), 1 - h), width: w, height: h)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?(); return }
        if event.modifierFlags.contains(.option) {
            panStart = event.locationInWindow; cropAtPanStart = crop
        } else {
            window?.performDrag(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = panStart else { return }
        let p = event.locationInWindow
        let dx = (p.x - start.x) / bounds.width * cropAtPanStart.width
        let dy = (p.y - start.y) / bounds.height * cropAtPanStart.height
        crop = clamp(cropAtPanStart.offsetBy(dx: -dx, dy: dy))
        onManualCrop?()
    }

    override func mouseUp(with event: NSEvent) { panStart = nil }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { resizeWindow(by: event.scrollingDeltaY); return }
        let factor = 1 - event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)
        let p = convert(event.locationInWindow, from: nil)
        let ax = crop.minX + p.x / bounds.width * crop.width
        let ay = crop.minY + (1 - p.y / bounds.height) * crop.height
        crop = clamp(CGRect(x: ax - (ax - crop.minX) * factor, y: ay - (ay - crop.minY) * factor,
                            width: crop.width * factor, height: crop.height * factor))
        onManualCrop?()
    }

    // Grow or shrink the window around its top-center, so it stays pinned under the camera.
    private func resizeWindow(by delta: CGFloat) {
        guard let win = window else { return }
        let f = win.frame
        let w = min(max(f.width * (1 + delta * 0.01), 200), 2400), h = w * f.height / f.width
        win.setFrame(NSRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h), display: true)
        onResize?()
    }
}


// The Eyeline Chrome add-on sends the other person's Meet video here, frame by frame, over a private
// connection that only this Mac can reach. Each frame is a 32-byte header (size, pixel layout,
// color) and the pixel planes exactly as Chrome decoded them, so nothing is scaled or re-compressed.
final class AddonServer {
    static let port: NWEndpoint.Port = 47231
    var onFrame: ((CMSampleBuffer, CGSize) -> Void)?
    var onIdle: (() -> Void)?
    private let queue = DispatchQueue(label: "eyeline.addon")
    private var listener: NWListener?
    private var pool: CVPixelBufferPool?
    private var poolKey = ""
    private var active: ObjectIdentifier?
    // The add-on is installed (it connected in the last 30 days): Meet is shown only through it.
    var installed: Bool {
        guard let seen = UserDefaults.standard.object(forKey: "addonLastSeen") as? Date else { return false }
        return Date().timeIntervalSince(seen) < 30 * 86400
    }
    private var activeLast = Date.distantPast

    func start() {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 64 << 20
        // Only Meet pages may send video; any other site is turned away.
        ws.setClientRequestHandler(queue) { _, headers in
            let origin = headers.first { $0.name.lowercased() == "origin" }?.value ?? ""
            return NWProtocolWebSocket.Response(status: origin == "https://meet.google.com" ? .accept : .reject,
                                                subprotocol: nil, additionalHeaders: nil)
        }
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: Self.port)
        params.allowLocalEndpointReuse = true
        do { listener = try NWListener(using: params) } catch { log("add-on listener failed: \(error)"); return }
        listener?.newConnectionHandler = { [weak self] c in
            log("add-on connected")
            UserDefaults.standard.set(Date(), forKey: "addonLastSeen")
            c.start(queue: self?.queue ?? .main)
            self?.receive(c)
        }
        listener?.stateUpdateHandler = { if case .failed(let e) = $0 { log("add-on listener: \(e)") } }
        listener?.start(queue: queue)
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, ctx, _, err in
            guard let self else { return }
            if err != nil { c.cancel(); return }
            if let data, let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch meta.opcode {
                case .binary:
                    // With two Meet tabs open, stay on the one already showing; another takes over only
                    // once the first has sent nothing for two seconds.
                    let id = ObjectIdentifier(c), now = Date()
                    if id != self.active && now.timeIntervalSince(self.activeLast) < 2 { break }
                    if id != self.active { log("add-on: showing tab \(id.hashValue)") }
                    if let (sb, size) = self.sampleBuffer(data) { self.active = id; self.activeLast = now; self.onFrame?(sb, size) }
                case .text:
                    let id = ObjectIdentifier(c)
                    if String(decoding: data, as: UTF8.self) == "idle", id == self.active || Date().timeIntervalSince(self.activeLast) >= 2 {
                        self.onIdle?()
                    }
                case .close: log("add-on disconnected"); c.cancel(); return
                default: break
                }
            }
            self.receive(c)
        }
    }

    private func sampleBuffer(_ data: Data) -> (CMSampleBuffer, CGSize)? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (CMSampleBuffer, CGSize)? in
            guard raw.count >= 32 else { return nil }
            func u32(_ at: Int) -> Int { Int(UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: at, as: UInt32.self))) }
            guard u32(0) == 0x45594c31 else { return nil }
            let w = u32(4), h = u32(8), format = u32(12), matrix = u32(16), full = u32(20) == 1
            let cw = (w + 1) / 2, ch = (h + 1) / 2
            let need = format == 2 ? w * h * 4 : w * h + cw * ch * 2
            guard w > 0, h > 0, w <= 8192, h <= 8192, raw.count >= 32 + need else { return nil }
            let src = raw.baseAddress! + 32
            let pf = format == 2 ? kCVPixelFormatType_32BGRA
                : full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            guard let pb = makeBuffer(w, h, pf) else { return nil }
            CVPixelBufferLockBaseAddress(pb, [])
            defer { CVPixelBufferUnlockBaseAddress(pb, []) }
            func copyRows(_ plane: Int, _ from: UnsafeRawPointer, _ rowBytes: Int, _ rows: Int) {
                let dst = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
                for y in 0..<rows { memcpy(dst + y * stride, from + y * rowBytes, rowBytes) }
            }
            if format == 2 {
                let dst = CVPixelBufferGetBaseAddress(pb)!, stride = CVPixelBufferGetBytesPerRow(pb)
                for y in 0..<h { memcpy(dst + y * stride, src + y * w * 4, w * 4) }
            } else {
                copyRows(0, src, w, h)
                let chroma = src + w * h
                if format == 1 {
                    copyRows(1, chroma, cw * 2, ch)
                } else {
                    // I420 keeps blue and red in separate planes; the display wants them interleaved.
                    let u = chroma.assumingMemoryBound(to: UInt8.self), v = u + cw * ch
                    let dst = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
                    let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
                    for y in 0..<ch {
                        let row = dst + y * stride, ur = u + y * cw, vr = v + y * cw
                        for x in 0..<cw { row[2 * x] = ur[x]; row[2 * x + 1] = vr[x] }
                    }
                }
                let m = matrix == 1 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : matrix == 2 ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_601_4
                let p = matrix == 1 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : matrix == 2 ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_SMPTE_C
                CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, m, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, p, .shouldPropagate)
                CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
            }
            var desc: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &desc)
            guard let desc else { return nil }
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: desc, sampleTiming: &timing, sampleBufferOut: &sb)
            return sb.map { ($0, CGSize(width: w, height: h)) }
        }
    }

    private func makeBuffer(_ w: Int, _ h: Int, _ pf: OSType) -> CVPixelBuffer? {
        let key = "\(w)x\(h)/\(pf)"
        if key != poolKey {
            let attrs: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: pf, kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                                          kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolKey = key
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
        return pb
    }
}


// "Show me": your own camera as a small tile in the corner of the other person's video, the way Meet
// shows you. It comes straight from the camera, so it's full quality, and it's mirrored like a mirror.
// An external camera (your Cam Link) wins over the built-in one.
final class SelfView {
    let session = AVCaptureSession()
    let preview: AVCaptureVideoPreviewLayer
    var aspect: CGFloat = 16 / 9

    init() {
        preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.backgroundColor = NSColor.black.cgColor
        preview.cornerRadius = 8
        preview.masksToBounds = true
        preview.borderWidth = 1
        preview.borderColor = NSColor.white.withAlphaComponent(0.25).cgColor
    }

    func camera() -> AVCaptureDevice? {
        let found = AVCaptureDevice.DiscoverySession(deviceTypes: [.external, .builtInWideAngleCamera],
                                                     mediaType: .video, position: .unspecified).devices
        return found.first { $0.deviceType == .external } ?? found.first
    }

    func start(_ ready: @escaping () -> Void) {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async {
                guard ok else { log("camera not allowed"); return }
                guard let dev = self.camera(), let input = try? AVCaptureDeviceInput(device: dev) else { log("no camera"); return }
                self.session.beginConfiguration()
                self.session.inputs.forEach { self.session.removeInput($0) }
                if self.session.canAddInput(input) { self.session.addInput(input) }
                self.session.commitConfiguration()
                if let c = self.preview.connection, c.isVideoMirroringSupported {
                    c.automaticallyAdjustsVideoMirroring = false
                    c.isVideoMirrored = true
                }
                let d = CMVideoFormatDescriptionGetDimensions(dev.activeFormat.formatDescription)
                if d.width > 0, d.height > 0 { self.aspect = CGFloat(d.width) / CGFloat(d.height) }
                log("showing you: \(dev.localizedName) \(d.width)x\(d.height)")
                DispatchQueue.global().async { self.session.startRunning() }
                ready()
            }
        }
    }

    func stop() {
        preview.removeFromSuperlayer()
        DispatchQueue.global().async { self.session.stopRunning() }
    }
}

final class Eyeline: NSObject, NSApplicationDelegate, SCStreamOutput, SCStreamDelegate {
    var panel: NSPanel!
    var view: VideoView!
    var statusItem: NSStatusItem!
    var stream: SCStream?
    var current: (app: CallApp, window: SCWindow)?
    var detecting = false
    var lastShownSave = Date.distantPast
    var pending: CGRect?
    var auto = true
    var paused = false
    let addon = AddonServer()
    var addonActive = false
    var addonLast = Date.distantPast
    var addonFrames = 0
    var addonAspect: CGFloat = 0
    var addonIdleLast = Date.distantPast
    var addonIdleSince = Date.distantPast
    var me: SelfView?

    func applicationDidFinishLaunching(_ n: Notification) {
        let screen = NSScreen.main!.frame
        let w: CGFloat = 640, h: CGFloat = 360
        panel = NSPanel(contentRect: NSRect(x: screen.midX - w / 2, y: screen.maxY - h, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        panel.level = .statusBar            // sits over the menu bar, flush with the top edge
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none          // keep Eyeline out of your screen shares where macOS allows it
        panel.setFrameAutosaveName("EyelinePanel")
        view = VideoView(frame: panel.contentView!.bounds)
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        view.onManualCrop = { [weak self] in self?.auto = false; self?.fitPanelToCrop() }
        view.onReset = { [weak self] in self?.auto = true; self?.frameTile() }
        view.onResize = { [weak self] in self?.pinTop() }
        view.onCropApplied = { [weak self] _ in self?.reconfigure() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Eyeline")
        rebuildMenu()

        addon.onFrame = { [weak self] sb, size in DispatchQueue.main.async { self?.showAddon(sb, size) } }
        addon.onIdle = { [weak self] in DispatchQueue.main.async { self?.addonIdle() } }
        addon.start()
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            if let self, self.addonActive, Date().timeIntervalSince(self.addonLast) > 2 { self.endAddon("frames stopped") }
        }

        if UserDefaults.standard.bool(forKey: "showMe") { toggleMe() }
        // Debug: what the top of the screen looks like, so it can be checked from another machine.
        if debugMode {
            Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in
                guard let s = NSScreen.main?.frame else { return }
                SCScreenshotManager.captureImage(in: CGRect(x: s.midX - 1400, y: 0, width: 2800, height: 600)) { img, _ in
                    guard let img else { return }
                    autoreleasepool { try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/eyeline-top.png")) }
                }
            }
        }

        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.scan() }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in if self?.auto == true { self?.frameTile() } }
        scan()
    }

    func rebuildMenu() {
        let menu = NSMenu()
        let status = paused ? "Paused" : addonActive ? "Showing Google Meet" : current.map { "Showing \($0.app.label)" } ?? "Waiting for a call…"
        let state = NSMenuItem(title: status, action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Move to top center", action: #selector(recenter), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Frame automatically", action: #selector(resetCrop), keyEquivalent: "").target = self
        let showMe = NSMenuItem(title: "Show me", action: #selector(toggleMe), keyEquivalent: "")
        showMe.target = self
        showMe.state = me != nil ? .on : .off
        menu.addItem(showMe)
        menu.addItem(withTitle: paused ? "Resume" : "Pause", action: #selector(togglePause), keyEquivalent: "").target = self
        menu.addItem(.separator())
        let login = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = loginAgent.isOn ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Eyeline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        // Right-clicking the video opens the same menu.
        view.menu = menu.copy() as? NSMenu
    }

    @objc func togglePause() {
        paused.toggle()
        if paused { stop(); current = nil; endAddon("paused"); panel.orderOut(nil) } else { scan() }
        rebuildMenu()
    }

    @objc func toggleMe() {
        if let m = me { m.stop(); me = nil; view.selfTile = nil }
        else { let m = SelfView(); me = m; m.start { [weak self] in self?.view.selfTile = m } }
        UserDefaults.standard.set(me != nil, forKey: "showMe")
        rebuildMenu()
    }

    @objc func toggleLogin() {
        if loginAgent.isOn { loginAgent.off() } else { loginAgent.on() }
        rebuildMenu()
    }

    // Opening Eyeline again (Spotlight, Raycast, the Applications folder) brings the video back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if paused { togglePause() }
        recenter()
        if current != nil || addonActive { panel.orderFrontRegardless() }
        return false
    }

    @objc func recenter() {
        let s = NSScreen.main!.frame, f = panel.frame
        panel.setFrameOrigin(NSPoint(x: s.midX - f.width / 2, y: s.maxY - f.height))
    }
    @objc func resetCrop() { view.onReset?() }

    // Keeps the window glued to the top edge of the screen.
    func pinTop() {
        guard let s = panel.screen?.frame ?? NSScreen.main?.frame else { return }
        var f = panel.frame
        f.origin.y = s.maxY - f.height
        panel.setFrame(f, display: true)
    }

    // Window takes the shape of the video, keeping its width, so nothing is cut off or letterboxed.
    func fitPanelToCrop() {
        guard let win = current?.window else { return }
        let aspect = (view.crop.width * win.frame.width) / (view.crop.height * win.frame.height)
        guard aspect.isFinite, aspect > 0.2, aspect < 5 else { return }
        var f = panel.frame
        let h = (f.width / aspect).rounded()
        if abs(h - f.height) < 2 { return }
        let top = f.maxY
        f.size.height = h
        f.origin.y = top - h
        panel.setFrame(f, display: true)
    }

    func frameTile() {
        guard let cur = current, !detecting else { return }
        guard cur.app.autoFrame else { apply(CGRect(x: 0, y: 0, width: 1, height: 1)); return }
        detecting = true
        let c = SCStreamConfiguration()
        c.width = 1000; c.height = max(200, Int(1000 * cur.window.frame.height / cur.window.frame.width))
        c.showsCursor = false
        SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: cur.window), configuration: c) { [weak self] img, err in
            guard let img else {
                if debugMode { log("snapshot failed: \(err?.localizedDescription ?? "?")") }
                DispatchQueue.main.async { self?.detecting = false }; return
            }
            let (tile, debug) = pickTile(in: img)
            if debugMode { log("read \(img.width)x\(img.height): \(debug.count) tiles, pick \(tile.map { String(format: "%.2f %.2f %.2f %.2f", $0.minX, $0.minY, $0.width, $0.height) } ?? "none")") }     // runs off the main thread; text reading takes a moment
            DispatchQueue.main.async {
                guard let self else { return }
                self.detecting = false
                guard self.auto, self.current?.window.windowID == cur.window.windowID,
                      let tile else { return }   // nothing found: keep the last framing
                if debugMode { saveDebug(img, debug, tile) }
                // Only move after two reads agree, so resizing the call window doesn't make it jump.
                if let prev = self.pending, close(prev, tile) {
                    self.apply(tile)
                }
                self.pending = tile
            }
        }
    }

    func apply(_ target: CGRect) {
        if !close(view.crop, target) {
            view.crop = target
            log("framed \(String(format: "x %.2f y %.2f w %.2f h %.2f", target.minX, target.minY, target.width, target.height))")
        }
        fitPanelToCrop()
    }

    // Video from the add-on wins over everything: it's the other person's own stream. The window
    // appears once a few frames are in, keeps its width, and changes shape only when the video does,
    // so Meet stepping the quality up at the start of a call doesn't make it jump.
    func showAddon(_ sb: CMSampleBuffer, _ size: CGSize) {
        guard !paused else { return }
        addonLast = Date()
        if !addonActive {
            addonFrames += 1
            if addonFrames < 10 { return }
            stop(); current = nil
            addonActive = true
            addonAspect = 0
            log("showing Google Meet from the add-on, \(Int(size.width))x\(Int(size.height))")
            rebuildMenu()
        }
        let aspect = size.width / size.height
        if abs(aspect - addonAspect) > 0.01 * aspect {
            addonAspect = aspect
            var f = panel.frame
            let top = f.maxY
            f.size.height = (f.width / aspect).rounded()
            f.origin.y = top - f.size.height
            panel.setFrame(f, display: true)
            pinTop()
        }
        view.show(sb)
        if !panel.isVisible { panel.orderFrontRegardless(); pinTop() }
        if debugMode { saveShown(sb) }
    }

    // Meet goes without video for a moment when it moves the call into its floating window; only hide
    // once there has been no video for two seconds.
    func addonIdle() {
        let now = Date()
        if now.timeIntervalSince(addonIdleLast) > 1.5 { addonIdleSince = now }
        addonIdleLast = now
        if now.timeIntervalSince(addonIdleSince) >= 2 || !addonActive { endAddon("no video") }
    }

    func endAddon(_ why: String) {
        addonFrames = 0
        guard addonActive else { return }
        addonActive = false
        view.clear()
        panel.orderOut(nil)
        log("add-on stopped: \(why)")
        rebuildMenu()
        scan()
    }

    func saveShown(_ sb: CMSampleBuffer) {
        guard Date().timeIntervalSince(lastShownSave) > 3, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        lastShownSave = Date()
        autoreleasepool {
            let ci = CIImage(cvPixelBuffer: pb)
            if let cg = debugCI.createCGImage(ci, from: ci.extent) {
                try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/eyeline-shown.png"))
            }
        }
    }

    func scan() {
        guard !paused, !addonActive else { return }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self else { return }
            guard let content else {
                if let error { log("no window list: \(error.localizedDescription)") }
                return
            }
            var found: (CallApp, SCWindow)?
            // With the add-on installed, Eyeline only ever shows what the add-on sends: never a screen
            // capture of Meet (its tiles have labels, and a crashed or closing tab would show instead).
            let addonIdle = Date().timeIntervalSince(self.addonIdleLast) < 3 || self.addon.installed
            for app in callApps where !(addonIdle && app.key == "meet") {
                let candidates = content.windows.filter(app.matches)
                if debugMode && !candidates.isEmpty {
                    let d = candidates.map { "\($0.windowID) pid \($0.owningApplication?.processID ?? 0) on \($0.isOnScreen) layer \($0.windowLayer) \(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ", ")
                    if d != lastCandidates { lastCandidates = d; log("candidates \(app.label): \(d)") }
                }
                // On-screen windows first (a minimized one shows nothing), then floating ones, then the biggest.
                if let best = candidates.max(by: { a, b in
                    if a.isOnScreen != b.isOnScreen { return b.isOnScreen }
                    if (a.windowLayer != 0) != (b.windowLayer != 0) { return b.windowLayer != 0 }
                    return a.frame.width * a.frame.height < b.frame.width * b.frame.height
                }) { found = (app, best); break }
            }
            DispatchQueue.main.async { self.update(found) }
        }
    }

    func update(_ found: (CallApp, SCWindow)?) {
        guard let (app, win) = found else {
            if current != nil { stop(); current = nil; panel.orderOut(nil); rebuildMenu(); log("call ended") }
            return
        }
        if let cur = current, cur.window.windowID == win.windowID {
            let resized = cur.window.frame.size != win.frame.size
            if resized || cur.window.title != win.title { current = (app, win) }
            if resized { reconfigure() }
            return
        }
        stop()
        current = (app, win)
        auto = true
        pending = nil
        view.crop = CGRect(x: 0, y: 0, width: 1, height: 1)
        log("showing \(app.label): |\(win.title ?? "")| layer \(win.windowLayer)")
        start()
        panel.orderFrontRegardless()
        pinTop()
        rebuildMenu()
    }

    // Captures only the cropped part of the window, pixel for pixel, so nothing is scaled twice.
    func config(for win: SCWindow) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        let scale = NSScreen.screens.first { $0.frame.intersects(win.frame) }?.backingScaleFactor ?? 1
        let k = view.crop
        let src = CGRect(x: k.minX * win.frame.width, y: k.minY * win.frame.height,
                         width: k.width * win.frame.width, height: k.height * win.frame.height).integral
        c.sourceRect = src
        c.width = max(2, Int(src.width * scale))
        c.height = max(2, Int(src.height * scale))
        c.scalesToFit = false
        c.captureResolution = .best
        if let name = NSScreen.main?.colorSpace?.cgColorSpace?.name { c.colorSpaceName = name }
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = false
        c.queueDepth = 4
        return c
    }

    func start() {
        guard let win = current?.window else { return }
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: win), configuration: config(for: win), delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            s.startCapture { err in if let err { log("start failed: \(err.localizedDescription)") } }
            stream = s
        } catch { log("stream failed: \(error.localizedDescription)") }
    }

    func reconfigure() {
        guard let win = current?.window else { return }
        stream?.updateConfiguration(config(for: win)) { _ in }
    }

    func stop() {
        stream?.stopCapture { _ in }
        stream = nil
        view.clear()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        guard !addonActive else { return }
        view.show(sb)
        if debugMode { saveShown(sb) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        log("stream stopped: \(error.localizedDescription)")
        // The call window went away (closed, quit): hide instead of leaving a black window on top.
        DispatchQueue.main.async {
            self.stream = nil
            self.current = nil
            self.view.clear()
            if !self.addonActive { self.panel.orderOut(nil) }
            self.rebuildMenu()
        }
    }
}

// One Eyeline at a time. The copy the launch agent runs is the one that gets reopened after a crash, so a
// copy opened by hand hands over to it; a launch-agent copy waits briefly for a hand-opened one to leave.
// Opens at login through a launch agent that also reopens Eyeline if it ever crashes mid-call. A plain
// ~/Library/LaunchAgents plist, not SMAppService: the system's record of the SMAppService agent still
// holds the revoked certificate's team and can't be reset per app, so launchd refused every ad hoc build.
struct LoginAgent {
    let label = "net.g27.eyeline.agent"
    var plist: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist") }
    var isOn: Bool { FileManager.default.fileExists(atPath: plist.path) }
    func on() {
        guard let src = Bundle.main.url(forResource: label, withExtension: "plist") else { return log("open at login: plist missing") }
        try? FileManager.default.removeItem(at: plist)
        do { try FileManager.default.copyItem(at: src, to: plist) } catch { return log("open at login: \(error.localizedDescription)") }
        launchctl("bootstrap", "gui/\(getuid())", plist.path)
    }
    // Quitting stays quit, so the running copy is left alone; it just won't open at the next login.
    func off() { try? FileManager.default.removeItem(at: plist) }
    @discardableResult func launchctl(_ args: String...) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        try? p.run(); p.waitUntilExit()
        return p.terminationStatus
    }
}
let loginAgent = LoginAgent()
let fromAgent = ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "net.g27.eyeline.agent"
func otherCopies() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "net.g27.eyeline")
        .filter { $0.processIdentifier != getpid() }
}
if fromAgent {
    for _ in 0..<30 where !otherCopies().isEmpty { usleep(100_000) }
    otherCopies().forEach { $0.terminate() }
} else {
    if !otherCopies().isEmpty { exit(0) }
    // Earlier versions used a plain login item, then an SMAppService agent; move those over, once.
    if !UserDefaults.standard.bool(forKey: "loginAgentPlist") {
        try? SMAppService.mainApp.unregister()
        try? SMAppService.agent(plistName: "\(loginAgent.label).plist").unregister()
        loginAgent.on()
        UserDefaults.standard.set(true, forKey: "loginAgentPlist")
    }
    if loginAgent.isOn, loginAgent.launchctl("kickstart", "gui/\(getuid())/\(loginAgent.label)") == 0 { exit(0) }
}

let app = NSApplication.shared
let delegate = Eyeline()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
