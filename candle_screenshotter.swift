#!/usr/bin/env swift
// Run:   swift ~/Documents/candle_screenshotter.swift
// Debug: swift ~/Documents/candle_screenshotter.swift --debug
//
// PERMISSIONS NEEDED:
//   System Settings → Privacy → Accessibility    → allow Terminal
//   System Settings → Privacy → Screen Recording → allow Terminal

import Foundation
import CoreGraphics
import AppKit

// ════════════════════════════════════════════════════════════
//   SETTINGS
// ════════════════════════════════════════════════════════════

let FIRST_CARD_SCREEN_X: CGFloat = 300
let FIRST_CARD_SCREEN_Y: CGFloat = 300

let CARD_SCROLL_PT: CGFloat = 156   // distance to scroll list down

let BACK_X_PT: CGFloat = 17
let BACK_Y_PT: CGFloat = 138

let MAX_CHATS: Int = 200

let OPEN_APP_WAIT:   Double = 2.5
let CARD_CLICK_WAIT: Double = 1.4
let BACK_CLICK_WAIT: Double = 1.0
let SCROLL_WAIT:     Double = 0.6  // slightly longer to let scrollbars fade

let CHAT_SCROLL_UP_LINES: Int32 = 36

let BASE_OUT_DIR = NSHomeDirectory() + "/Downloads/CandleScreenshots"

// ════════════════════════════════════════════════════════════
//   Helpers
// ════════════════════════════════════════════════════════════

func pause(_ s: Double) { Thread.sleep(forTimeInterval: s) }

@discardableResult
func shell(_ cmd: String) -> String {
    let p = Process(); let pipe = Pipe()
    p.launchPath = "/bin/bash"; p.arguments = ["-c", cmd]
    p.standardOutput = pipe; p.standardError = Pipe()
    p.launch(); p.waitUntilExit()
    return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

func isoDate() -> String {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date())
}

func candleWindowBounds() -> CGRect {
    let raw = shell("osascript -e 'tell application \"System Events\" to tell process \"Candle\" to get bounds of window 1'")
    let parts = raw.split(separator: ",")
        .compactMap { CGFloat(Double($0.trimmingCharacters(in: .whitespaces)) ?? -1) }
    if parts.count == 4, parts[2] > parts[0] {
        return CGRect(x: parts[0], y: parts[1], width: parts[2]-parts[0], height: parts[3]-parts[1])
    }
    // Fallback
    if let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                             kCGNullWindowID) as? [[String:Any]] {
        for w in list {
            guard let owner = w[kCGWindowOwnerName as String] as? String,
                  owner.lowercased().contains("candle"),
                  let b = w[kCGWindowBounds as String] as? [String:CGFloat],
                  let W = b["Width"], W > 100 else { continue }
            return CGRect(x: b["X"]!,  y: b["Y"]!, width: W, height: b["Height"] ?? 800)
        }
    }
    return CGRect(x: 0, y: 39, width: 642, height: 951)
}
// ── Screen Color Checking (for retina coords 600, 97) ─────────
func isWhiteAt(x: Int, y: Int) -> Bool {
    // We snap a 1x1 pixel using screencapture to avoid capturing the whole screen just for one pixel
    let tmp = "/tmp/candle_pixel.png"
    shell("screencapture -x -R \(x),\(y),1,1 \"\(tmp)\"")
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tmp) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
          let pb = PixelBuffer(img) else { return false }
    
    // Check the first pixel
    if pb.bytes.count >= 3 {
        let r = Int(pb.bytes[0])
        let g = Int(pb.bytes[1])
        let b = Int(pb.bytes[2])
        // Allow a little tolerance for "white"
        return r > 240 && g > 240 && b > 240
    }
    return false
}
func snap(path: String) -> CGImage? {
    let win = candleWindowBounds()
    shell("screencapture -x -R \(Int(win.minX)),\(Int(win.minY)),\(Int(win.width)),\(Int(win.height)) \"\(path)\"")
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil)
    else { return nil }
    return img
}

// PixelBuffer for image comparison
struct PixelBuffer {
    let bytes: [UInt8]
    let width: Int
    let height: Int

    init?(_ img: CGImage) {
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &buf, width: w, height: h,
            bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        // Flatten
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        bytes = buf; width = w; height = h
    }
}

// Compare two images ignoring the rightmost 40 pixels (where scrollbars are)
func imagesAreSame(_ img1: CGImage, _ img2: CGImage) -> Bool {
    guard img1.width == img2.width, img1.height == img2.height else { return false }
    guard let pb1 = PixelBuffer(img1), let pb2 = PixelBuffer(img2) else { return false }
    
    // Sample every 5th pixel to be fast, avoiding scrollbar area
    let rightLimit = max(0, pb1.width - 40)
    for y in stride(from: 0, to: pb1.height, by: 5) {
        for x in stride(from: 0, to: rightLimit, by: 5) {
            let idx = (y * pb1.width + x) * 4
            // allow a tiny bit of rounding or compression diff just in case
            let rDiff = abs(Int(pb1.bytes[idx])   - Int(pb2.bytes[idx]))
            let gDiff = abs(Int(pb1.bytes[idx+1]) - Int(pb2.bytes[idx+1]))
            let bDiff = abs(Int(pb1.bytes[idx+2]) - Int(pb2.bytes[idx+2]))
            if rDiff > 5 || gDiff > 5 || bDiff > 5 {
                return false
            }
        }
    }
    return true
}

func click(x: CGFloat, y: CGFloat, delay: Double = 0) {
    let pt = CGPoint(x: x, y: y)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
            mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.06)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
            mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    if delay > 0 { pause(delay) }
}

func scrollAt(_ pt: CGPoint, lines: Int32) {
    CGWarpMouseCursorPosition(pt)
    Thread.sleep(forTimeInterval: 0.05)
    CGEvent(scrollWheelEvent2Source: nil, units: .line,
            wheelCount: 1, wheel1: lines, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
}

func drag(from: CGPoint, to: CGPoint, steps: Int = 20) {
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
            mouseCursorPosition: from, mouseButton: .left)?.post(tap: .cghidEventTap)
    Thread.sleep(forTimeInterval: 0.05)
    for i in 1...steps {
        let f  = CGFloat(i) / CGFloat(steps)
        let pt = CGPoint(x: from.x + (to.x-from.x)*f, y: from.y + (to.y-from.y)*f)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged,
                mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.01)
    }
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp,
            mouseCursorPosition: to, mouseButton: .left)?.post(tap: .cghidEventTap)
    pause(0.4)
}

func goBack() {
    let win = candleWindowBounds()
    click(x: win.minX + BACK_X_PT, y: win.minY + BACK_Y_PT, delay: BACK_CLICK_WAIT)
    shell("osascript -e 'tell application \"System Events\" to key code 33 using command down'")
    pause(0.3)
}

func scrollListDown() {
    let win = candleWindowBounds()
    drag(from: CGPoint(x: win.midX, y: win.midY + CARD_SCROLL_PT/2),
         to:   CGPoint(x: win.midX, y: win.midY - CARD_SCROLL_PT/2))
}

// ════════════════════════════════════════════════════════════
//   Main Loop
// ════════════════════════════════════════════════════════════

let runDir = BASE_OUT_DIR + "/" + isoDate()
shell("mkdir -p \"\(runDir)\"")

print(String(repeating: "═", count: 56))
print("  Candle Full Screenshotter")
print(String(repeating: "═", count: 56))

shell("open -a Candle"); pause(OPEN_APP_WAIT)

var emptyCount = 0

for chatIdx in 1...MAX_CHATS {
    print("\\n[Chat \(chatIdx)]  Entering...")
    
    // We haven't created the specific conversation folder yet.
    // The requirement: "folder of every conversation and names screenshot, chat_1, chat_2, if there is more than one screnshot for one convo, then chat_1.1,chat_1.2"
    let chatDir = "\(runDir)/chat_\(chatIdx)"
    shell("mkdir -p \"\(chatDir)\"")
    
    // 1. Keep trying to click the first card and enter the conversation until it's not the list view.
    // The list view has a white pixel at physical screen coords 600, 97.
    // CoreGraphics expects points, and on retina, screencapture -R takes physical pixels.
    var entered = false
    let retryLimit = 10
    
    for _ in 1...retryLimit {
        click(x: FIRST_CARD_SCREEN_X, y: FIRST_CARD_SCREEN_Y, delay: CARD_CLICK_WAIT)
        
        if !isWhiteAt(x: 600, y: 97) {
            entered = true
            break
        } else {
            print("  ✗ Still in list view (white pixel detected). Retrying...")
            pause(SCROLL_WAIT)
        }
    }
    
    if !entered {
        print("  ✗ Failed to enter chat \(chatIdx) after \(retryLimit) attempts. Stopping.")
        break
    }
    
    var subIdx = 1
    var lastImg: CGImage? = nil
    var hasScreenshots = false
    
    let win = candleWindowBounds()
    // Move mouse out of the way to avoid hover states
    CGWarpMouseCursorPosition(CGPoint(x: win.minX - 50, y: win.minY))
    
    // Take screenshots in a loop while scrolling UP until top is reached
    while true {
        let outPath = "\(chatDir)/chat_\(chatIdx).\(subIdx).png"
        
        guard let currentImg = snap(path: outPath) else {
            print("  ✗ Failed to snap screenshot.")
            break
        }
        
        if let previous = lastImg {
            if imagesAreSame(previous, currentImg) {
                // We reached the top!
                print("  ✓ Reached top. Identical to previous frame.")
                // delete the duplicate we just saved
                shell("rm \"\(outPath)\"")
                break
            }
        }
        
        print("  ✓ Saved chat_\(chatIdx).\(subIdx).png")
        hasScreenshots = true
        lastImg = currentImg
        subIdx += 1
        
        // Scroll UP
        scrollAt(CGPoint(x: win.midX, y: win.midY), lines: CHAT_SCROLL_UP_LINES)
        pause(SCROLL_WAIT)
    }
    
    // If we rename single screenshots to just "chat_1" -> if subIdx == 2, that means only chat_1.1.png exists
    if subIdx == 2 {
        let singlePath = "\(chatDir)/chat_\(chatIdx).1.png"
        let renamedPath = "\(chatDir)/chat_\(chatIdx).png"
        shell("mv \"\(singlePath)\" \"\(renamedPath)\"")
    }
    
    goBack()
    scrollListDown()
    
    // Let's stop if user wants or after max chats
    // Can't reliably check if list ended since no OCR, so we rely on MAX_CHATS or manual stop.
    // Wait, we can test if the list stopped moving by checking if list is same, but let's keep it simple.
    // Maybe checking if we took zero screenshots?
    if !hasScreenshots {
        print("  ✗ No screenshots taken. Stopping.")
        break
    }
}

print("\\n✓ Finished capturing chats to: \(runDir)")
shell("osascript -e 'display notification \"Finished screenshots\" with title \"Candle ✓\"'")
