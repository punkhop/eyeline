// Draws Eyeline's app icon: an eye on a dark rounded square, with a camera dot above it.
import AppKit
let size: CGFloat = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let inset: CGFloat = 100, rect = NSRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let shape = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(calibratedRed: 0.20, green: 0.22, blue: 0.30, alpha: 1),
           ending: NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.12, alpha: 1))!.draw(in: shape, angle: -90)
// camera dot at the top edge
NSColor(calibratedRed: 0.35, green: 0.85, blue: 0.55, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: size / 2 - 34, y: rect.maxY - 120, width: 68, height: 68)).fill()
let cfg = NSImage.SymbolConfiguration(pointSize: 420, weight: .medium).applying(.init(paletteColors: [.white]))
let eye = NSImage(systemSymbolName: "eye.fill", accessibilityDescription: nil)!.withSymbolConfiguration(cfg)!
let es = eye.size
eye.draw(in: NSRect(x: (size - es.width) / 2, y: (size - es.height) / 2 - 50, width: es.width, height: es.height))
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
