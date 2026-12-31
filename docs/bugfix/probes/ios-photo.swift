// Build with CloudexNative/{CloudexPhoto,SharedInbox}.swift. All inputs are synthetic.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
struct PhotoProbe {
    static func image(_ w: Int, _ h: Int, type: UTType, orientation: Int) -> Data {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(srgbRed: 0.08, green: 0.42, blue: 0.38, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w / 2, height: h))
        let storage = CFDataCreateMutable(nil, 0)!
        let destination = CGImageDestinationCreateWithData(storage, type.identifier as CFString, 1, nil)!
        let metadata: [CFString: Any] = [kCGImagePropertyOrientation: orientation,
                                        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 30.0,
                                                                        kCGImagePropertyGPSLatitudeRef: "N"]]
        CGImageDestinationAddImage(destination, context.makeImage()!, metadata as CFDictionary)
        precondition(CGImageDestinationFinalize(destination))
        return storage as Data
    }

    static func check(_ bytes: Data, wide: Bool, minimumSide: Int) {
        let source = CGImageSourceCreateWithData(bytes as CFData, nil)!
        precondition(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
        precondition(CGImageSourceGetStatus(source) == .statusComplete)
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)! as NSDictionary
        let w = properties[kCGImagePropertyPixelWidth] as! Int
        let h = properties[kCGImagePropertyPixelHeight] as! Int
        precondition((w > h) == wide && max(w, h) >= minimumSide, "Unexpected image \(w) × \(h)")
        precondition(w * h <= 4_210_688 && max(w, h) <= 8192 && bytes.count <= CloudexPhoto.maximumBytes)
        precondition((properties[kCGImagePropertyOrientation] as? Int ?? 1) == 1)
        precondition(properties[kCGImagePropertyGPSDictionary] == nil)
        let preview = CloudexPhoto.preview(bytes)!
        precondition(max(preview.width, preview.height) <= 512)
        print("  JPEG \(w) × \(h), \(bytes.count) bytes, upright, no GPS metadata")
    }

    static func checkInbox() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("cloudex-inbox-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let id = UUID().uuidString
        let item = SharedItem(id: id, text: "test", imageName: "\(id).jpg", createdAt: Date())
        let preview = folder.appendingPathComponent(item.imageName!)
        let payload = image(300, 150, type: .jpeg, orientation: 1)
        try JSONEncoder().encode(item).write(to: folder.appendingPathComponent("\(id).json"))
        try JSONEncoder().encode(item).write(to: folder.appendingPathComponent("duplicate.json"))
        precondition(CloudexShared.pendingItems(in: folder) == [item])
        precondition(CloudexShared.imageData(for: item, in: folder) == nil)
        try payload.write(to: preview)
        precondition(CloudexShared.imageData(for: item, in: folder) == payload)
        precondition(CloudexShared.remove(item, from: folder))
        precondition(CloudexShared.pendingItems(in: folder).isEmpty && !files.fileExists(atPath: preview.path))
        precondition(files.fileExists(atPath: folder.appendingPathComponent("duplicate.json").path))
        print("Inbox identity, preview and removal OK")
    }

    static func main() throws {
        try checkInbox()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cloudex-photo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        precondition(CloudexPhoto.jpeg(from: Data()) == nil)
        precondition(CloudexPhoto.jpeg(from: Data("not an image".utf8)) == nil)
        precondition(CloudexPhoto.jpeg(from: URL(string: "https://example.invalid/photo.jpg")!) == nil)
        let inputs: [(Int, Int, UTType, Int, Int)] = [
            (640, 320, .jpeg, 6, 640), (1170, 2532, .png, 1, 2532),
            (720, 12000, .png, 1, 8000), (8000, 6000, .heic, 1, 2300)
        ]
        for (w, h, type, rotation, minimum) in inputs {
            try autoreleasepool {
                let source = image(w, h, type: type, orientation: rotation)
                print("\(type.identifier) \(w) × \(h), EXIF orientation \(rotation)")
                try source.write(to: url, options: .atomic)
                let wide = rotation == 6 ? w < h : w > h
                check(CloudexPhoto.jpeg(from: url)!, wide: wide, minimumSide: minimum)
                check(CloudexPhoto.jpeg(from: source)!, wide: wide, minimumSide: minimum)
            }
        }
    }
}
