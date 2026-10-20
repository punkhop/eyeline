// Eyeline — shows the other person's video from a Meet, Zoom or FaceTime call
// in a frameless window pinned to the top of the screen, right under the webcam.
//
// Drag: move the window · Scroll: zoom the video · Option-drag: pan the video
// Command-scroll: resize the window · Double-click: reset the crop
import AppKit
import ScreenCaptureKit
import CoreMedia

// Which call window to show, in priority order, and where its video sits inside it.
struct CallApp {
    let key: String
    let label: String
    let matches: (SCWindow) -> Bool
    let defaultCrop: CGRect   // unit rect of the window, origin top-left
}

let callApps: [CallApp] = [
    CallApp(key: "zoom", label: "Zoom",
            matches: { $0.owningApplication?.bundleIdentifier == "us.zoom.xos" && ($0.title ?? "").contains("Meeting") },
            defaultCrop: CGRect(x: 0, y: 0.06, width: 1, height: 0.82)),
    CallApp(key: "facetime", label: "FaceTime",
            matches: { $0.owningApplication?.bundleIdentifier == "com.apple.FaceTime" && $0.frame.height > 200 },
            defaultCrop: CGRect(x: 0, y: 0, width: 1, height: 1)),
    CallApp(key: "meet", label: "Google Meet",
            matches: { w in
                guard let id = w.owningApplication?.bundleIdentifier, id.hasPrefix("com.google.Chrome") else { return false }
                let t = w.title ?? ""
                return t.hasPrefix("Meet - ") || t.hasPrefix("Meet – ") || t == "Picture-in-picture"
            },
            defaultCrop: CGRect(x: 0, y: 0.22, width: 1, height: 0.62)),
]

final class VideoView: NSView {
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1) { didSet { applyCrop() } }
    var onCropChanged: ((CGRect) -> Void)?
    var onReset: (() -> Void)?
    private var panStart: NSPoint?
    private var cropAtPanStart = CGRect.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.contentsGravity = .resizeAspectFill
        layer?.cornerRadius = 12
        layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]  // round the bottom only
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ surface: IOSurface) {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contents = surface
        CATransaction.commit()
    }

    func clear() { layer?.contents = nil }

    // CALayer's contentsRect has its origin at the bottom-left; the crop is stored top-left.
    private func applyCrop() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer?.contentsRect = CGRect(x: crop.minX, y: 1 - crop.maxY, width: crop.width, height: crop.height)
        CATransaction.commit()
    }

    private func clamp(_ r: CGRect) -> CGRect {
        let w = min(max(r.width, 0.1), 1), h = min(max(r.height, 0.1), 1)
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
    }

    override func mouseUp(with event: NSEvent) {
        if panStart != nil { panStart = nil; onCropChanged?(crop) }
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.command) { resizeWindow(by: event.scrollingDeltaY); return }
        let factor = 1 - event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.04)
        let p = convert(event.locationInWindow, from: nil)
        let ax = crop.minX + p.x / bounds.width * crop.width
        let ay = crop.minY + (1 - p.y / bounds.height) * crop.height
        let w = crop.width * factor, h = crop.height * factor
        crop = clamp(CGRect(x: ax - (ax - crop.minX) * factor, y: ay - (ay - crop.minY) * factor, width: w, height: h))
        onCropChanged?(crop)
    }

    // Grow or shrink the window around its top-center, so it stays pinned under the camera.
    private func resizeWindow(by delta: CGFloat) {
        guard let win = window else { return }
        let f = win.frame
        let factor = 1 + delta * 0.01
        let w = min(max(f.width * factor, 200), 2400), h = w * f.height / f.width
        win.setFrame(NSRect(x: f.midX - w / 2, y: f.maxY - h, width: w, height: h), display: true)
    }
}

final class Eyeline: NSObject, NSApplicationDelegate, SCStreamOutput, SCStreamDelegate {
    var panel: NSPanel!
    var view: VideoView!
    var statusItem: NSStatusItem!
    var stream: SCStream?
    var current: (app: CallApp, window: SCWindow)?
    var timer: Timer?

    func applicationDidFinishLaunching(_ n: Notification) {
        let screen = NSScreen.main!.frame
        let w: CGFloat = 640, h: CGFloat = 360
        panel = NSPanel(contentRect: NSRect(x: screen.midX - w / 2, y: screen.maxY - h, width: w, height: h),
                        styleMask: [.borderless, .nonactivatingPanel, .resizable],
                        backing: .buffered, defer: false)
        panel.level = .statusBar            // sits over the menu bar, flush with the top edge
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none           // keep it out of your own screen shares
        panel.setFrameAutosaveName("EyelinePanel")
        view = VideoView(frame: panel.contentView!.bounds)
        view.autoresizingMask = [.width, .height]
        panel.contentView = view
        view.onCropChanged = { [weak self] crop in
            guard let key = self?.current?.app.key else { return }
            UserDefaults.standard.set(NSStringFromRect(crop), forKey: "crop.\(key)")
        }
        view.onReset = { [weak self] in
            guard let app = self?.current?.app else { return }
            UserDefaults.standard.removeObject(forKey: "crop.\(app.key)")
            self?.view.crop = app.defaultCrop
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "Eyeline")
        rebuildMenu()

        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.scan() }
        scan()
    }

    func rebuildMenu() {
        let menu = NSMenu()
        let state = NSMenuItem(title: current.map { "Showing \($0.app.label)" } ?? "Waiting for a call…", action: nil, keyEquivalent: "")
        state.isEnabled = false
        menu.addItem(state)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Move to top center", action: #selector(recenter), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Reset crop", action: #selector(resetCrop), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Eyeline", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
    }

    @objc func recenter() {
        let s = NSScreen.main!.frame, f = panel.frame
        panel.setFrameOrigin(NSPoint(x: s.midX - f.width / 2, y: s.maxY - f.height))
    }
    @objc func resetCrop() { view.onReset?() }

    func scan() {
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { [weak self] content, error in
            guard let self else { return }
            guard let content else {
                if let error { NSLog("Eyeline: \(error.localizedDescription)") }
                return
            }
            var found: (CallApp, SCWindow)?
            for app in callApps {
                let candidates = content.windows.filter(app.matches)
                if let best = candidates.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
                    found = (app, best); break
                }
            }
            DispatchQueue.main.async { self.update(found) }
        }
    }

    func update(_ found: (CallApp, SCWindow)?) {
        guard let (app, win) = found else {
            if current != nil { stop(); current = nil; panel.orderOut(nil); rebuildMenu() }
            return
        }
        if let cur = current, cur.window.windowID == win.windowID {
            if cur.window.frame.size != win.frame.size { current = (app, win); reconfigure() }
            return
        }
        stop()
        current = (app, win)
        if let saved = UserDefaults.standard.string(forKey: "crop.\(app.key)") {
            view.crop = NSRectFromString(saved)
        } else {
            view.crop = app.defaultCrop
        }
        start()
        panel.orderFrontRegardless()
        rebuildMenu()
    }

    func config(for win: SCWindow) -> SCStreamConfiguration {
        let c = SCStreamConfiguration()
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        c.width = Int(win.frame.width * scale)
        c.height = Int(win.frame.height * scale)
        c.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.showsCursor = false
        c.queueDepth = 4
        return c
    }

    func start() {
        guard let win = current?.window else { return }
        let filter = SCContentFilter(desktopIndependentWindow: win)
        let s = SCStream(filter: filter, configuration: config(for: win), delegate: self)
        do {
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            s.startCapture { err in if let err { NSLog("Eyeline start: \(err.localizedDescription)") } }
            stream = s
        } catch { NSLog("Eyeline: \(error.localizedDescription)") }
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
              SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb),
              let surface = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        view.show(surface)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { self.stream = nil; self.current = nil }
    }
}

let app = NSApplication.shared
let delegate = Eyeline()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
