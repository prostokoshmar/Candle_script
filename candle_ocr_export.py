import os
import re
import json
import glob
import subprocess

# ════════════════════════════════════════════════════════════
#   SETTINGS
# ════════════════════════════════════════════════════════════
BASE_DIR = os.path.expanduser("~/Downloads/CandleScreenshots")
OUT_JSON = os.path.expanduser("~/Downloads/Candle_OCR_Export.json")

NOISE_WORDS = {
    "candle.", "Candle", "Conversations", "Catch Up", "Today", "All",
    "Photos", "Audio", "Saved", "Back", "←", "‹", "<",
    "Reply...", "Type a message", "Send", "•••", "...", "⋯", "•", "Type a message...",
    "Vv", "Vlad", "My", "Me"
}

# ════════════════════════════════════════════════════════════
#   MINI NATIVE SWIFT OCR WORKER (No slow Python dependencies)
# ════════════════════════════════════════════════════════════
SWIFT_SOURCE = """
import Cocoa
import Vision
import Foundation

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
        // Flip so row 0 = top of the image
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        bytes = buf; width = w; height = h
    }

    func color(x: Int, y: Int) -> (r: Int, g: Int, b: Int)? {
        guard x >= 0 && x < width && y >= 0 && y < height else { return nil }
        let o = (y * width + x) * 4
        return (Int(bytes[o]), Int(bytes[o+1]), Int(bytes[o+2]))
    }
}

let args = CommandLine.arguments.dropFirst()
var allResults: [String: Any] = [:]

for path in args {
    guard let img = NSImage(contentsOfFile: path),
          let cgImage = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { continue }
          
    let pb = PixelBuffer(cgImage)
          
    let req = VNRecognizeTextRequest()
    req.recognitionLanguages = ["uk-UA", "en-US"]
    req.usesLanguageCorrection = true
    try? VNImageRequestHandler(cgImage: cgImage, options: [:]).perform([req])

    var items: [[String: Any]] = []
    let iw = CGFloat(cgImage.width)
    let ih = CGFloat(cgImage.height)

    for obs in req.results ?? [] {
        guard let top = obs.topCandidates(1).first else { continue }
        
        // Skip emoji-only noise items that VNRecognizeText might generate if noise is detected
        let str = top.string.trimmingCharacters(in: .whitespaces)
        if str.count < 1 { continue }
        
        let bb = obs.boundingBox
        
        let bx = Int(bb.origin.x * iw)
        let bw = Int(bb.size.width * iw)
        let bh = Int(bb.size.height * ih)
        let by = Int((1 - bb.origin.y - bb.size.height) * ih)
        
        var owner = "unknown"
        
        if let pb = pb {
            // Increase the offset so we hit the colored bubble, not the edge text antialiasing
            let offset_y = max(60, Int(Double(bh) * 2.5))
            let cy = by + bh / 2
            let rows = [
                by - offset_y, by - Int(Double(offset_y)*0.75), by - offset_y/2, by - offset_y/4,
                cy,
                by + bh + offset_y/4, by + bh + offset_y/2, by + bh + Int(Double(offset_y)*0.75), by + bh + offset_y
            ]
            var purpleVotes = 0
            var greyVotes = 0
            
            for py in rows {
                for frac in [-1.5, -1.0, -0.75, -0.5, -0.25, 0.10, 0.30, 0.50, 0.70, 0.90, 1.25, 1.5, 1.75, 2.0, 2.5] {
                    let px = bx + Int(Double(bw) * frac)
                    if let c = pb.color(x: px, y: py) {
                        if c.r > 160 && c.g > 160 && c.b > 160 { continue } // skip white/light text pixels
                        if c.r < 18 && c.g < 18 && c.b < 18 { continue }    // skip pitch black background
                        
                        // Purple check (My messages) -> highly saturated blue/purple
                        if c.b - c.g > 20 && c.b > 35 { purpleVotes += 1 }
                        // Grey check (Partner messages) -> dark desaturated grey
                        else if c.r > 15 && abs(c.r - c.g) < 25 && abs(c.g - c.b) < 25 { greyVotes += 1 }
                    }
                }
            }
            if purpleVotes > greyVotes { owner = "me" }
            else if greyVotes > purpleVotes { owner = "partner" }
        }

        items.append([
            "text": str,
            "x": bb.origin.x * iw,
            "y": (1 - bb.origin.y - bb.size.height) * ih,
            "w": bb.size.width * iw,
            "h": bb.size.height * ih,
            "owner": owner
        ])
    }
    allResults[path] = [
        "width": iw,
        "height": ih,
        "items": items
    ]
}

let data = try! JSONSerialization.data(withJSONObject: allResults)
print(String(data: data, encoding: .utf8)!)
"""

def get_sub_id(filename):
    match = re.search(r'\.(\d+)\.png$', filename)
    if match:
        return int(match.group(1))
    return 1

def is_noise(text):
    t = text.strip()
    return t in NOISE_WORDS or len(t) == 0

def process_chats():
    # 1) Compile the Swift OCR worker exactly once
    print("Compiling native macOS OCR worker for blazing fast speeds...")
    swift_file = "/tmp/candle_ocr_worker.swift"
    bin_file = "/tmp/candle_ocr_worker"
    
    with open(swift_file, "w") as f:
        f.write(SWIFT_SOURCE)
        
    subprocess.run(["swiftc", swift_file, "-O", "-o", bin_file], check=True)
    print("Compiled successfully! Starting native extraction...\n")

    chat_dirs = []
    for root, dirs, files in os.walk(BASE_DIR):
        if os.path.basename(root).startswith("chat_"):
            chat_dirs.append(root)

    # Sort chat directories by parent folder (pack name) then by chat number
    def sort_key(d):
        parent = os.path.basename(os.path.dirname(d))
        chat_num = 0
        match = re.search(r'chat_(\d+)', os.path.basename(d))
        if match:
            chat_num = int(match.group(1))
        return (parent, chat_num)

    chat_dirs.sort(key=sort_key)

    results = []

    for chat_dir in chat_dirs:
        folder_name = os.path.relpath(chat_dir, BASE_DIR)
        pngs = glob.glob(os.path.join(chat_dir, "*.png"))
        if not pngs:
            continue
        
        # Sort descending (highest sub_id first = top of the chat)
        pngs.sort(key=lambda x: get_sub_id(x), reverse=True)
        
        print(f"Processing {folder_name} ({len(pngs)} images)...")
        
        # Pass all images for THIS chat folder to the native swift worker at once
        cmd = [bin_file] + pngs
        proc = subprocess.run(cmd, capture_output=True, text=True)
        
        if not proc.stdout:
             print("  - no text found.")
             continue
             
        try:
            ocr_batch_data = json.loads(proc.stdout)
        except Exception as e:
            print(f"  - error reading native JSON: {e}")
            continue
        
        # Extract Question Text across multiple images
        chat_question = ""
        for png in pngs:
            data = ocr_batch_data.get(png)
            if not data: continue
            
            w = data["width"]
            h = data["height"]
            top_limit = h * 0.18
            
            # Read question block from the VERY first frame (the top of the chat)
            # Since PNGs are sorted descending, `pngs[0]` is the top of the chat
            if png == pngs[0]:
                for item in data["items"]:
                    text = item["text"]
                    if is_noise(text): continue
                    
                    min_x = item["x"]
                    max_x = item["x"] + item["w"]
                    min_y = item["y"]
                    max_y = item["y"] + item["h"]
                    center_y = (min_y + max_y) / 2
                    center_x = (min_x + max_x) / 2
                    
                    if center_y < top_limit and center_x < w * 0.90:
                        chat_question += text + " "
        
        # Now process all bubbles
        ordered_messages = []
        for png in pngs:
            data = ocr_batch_data.get(png)
            if not data:
                continue
                
            w = data["width"]
            h = data["height"]
            
            top_limit = h * 0.18
            bottom_bar_limit = h - (h * 0.12)
            
            frame_bubbles = []
            
            for item in data["items"]:
                text = item["text"]
                if is_noise(text):
                    continue
                    
                owner = item.get("owner", "unknown")
                
                min_x = item["x"]
                max_x = item["x"] + item["w"]
                min_y = item["y"]
                max_y = item["y"] + item["h"]
                
                center_x = (min_x + max_x) / 2
                center_y = (min_y + max_y) / 2
                
                # Ignore bottom input bar area
                if center_y > bottom_bar_limit:
                    continue
                
                # Below top limit: Identify chat bubbles
                if center_y >= top_limit:
                    if owner == "me":
                        frame_bubbles.append({"owner": "me", "text": text, "y": center_y, "x": min_x})
                    elif owner == "partner":
                        frame_bubbles.append({"owner": "partner", "text": text, "y": center_y, "x": min_x})
                    else:
                        # Fallback to horizontal position if colors didn't cleanly identify it
                        if center_x > w * 0.50:  # Right side (Me)
                            frame_bubbles.append({"owner": "me", "text": text, "y": center_y, "x": min_x})
                        elif center_x < w * 0.50: # Left side (Partner)
                            frame_bubbles.append({"owner": "partner", "text": text, "y": center_y, "x": min_x})
            
            # Sort bubbles top to bottom for this frame
            frame_bubbles.sort(key=lambda b: b['y'])
            
            for b in frame_bubbles:
                text = b['text'].strip()
                # Check recent messages to avoid duplicate reads across scrolling frames
                recent_texts = [m['text'] for m in ordered_messages[-15:]]
                if text not in recent_texts:
                    ordered_messages.append(b)
                    
        # Clean up question text and prefixes
        chat_question = chat_question.strip()
        for prefix in ["‹", "<", "←", "•", "Candle "]:
            if chat_question.startswith(prefix):
                chat_question = chat_question[len(prefix):].strip()

        my_msgs = []
        partner_msgs = []
        all_msgs = []
        
        for msg in ordered_messages:
            if msg['owner'] == 'me':
                my_msgs.append(msg['text'])
            else:
                partner_msgs.append(msg['text'])
            
            all_msgs.append({"sender": msg['owner'], "text": msg['text']})
            
        results.append({
            "folder": folder_name,
            "question": chat_question,
            "my_messages": my_msgs,
            "partner_messages": partner_msgs,
            "all_messages": all_msgs
        })

        # Incremental save after every single chat
        with open(OUT_JSON, "w", encoding="utf-8") as f:
            json.dump(results, f, ensure_ascii=False, indent=2)
            
        print(f"   ✓ Exported {folder_name} ({len(results)} total processed)")

    print(f"\n✓ Finished entirely. Saved {len(results)} OCR conversations to {OUT_JSON}")
    os.system(f"osascript -e 'display notification \"Exported {len(results)} chats via OCR\" with title \"Candle OCR ✓\"'")

if __name__ == "__main__":
    process_chats()