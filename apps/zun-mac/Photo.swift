import Foundation
import ImageIO
import UniformTypeIdentifiers

// Only the pending local turn carries the resized pixels. No EXIF or source path.
struct ChatPhoto {
    let jpeg: Data
    let selection: UUID

    init(url: URL, selection: UUID) throws {
        let attr = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, attr.isRegularFile == true, attr.isSymbolicLink == false,
              let size = attr.fileSize, (1...32*1024*1024).contains(size),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw Failure.invalid }
        try self.init(source: source, selection: selection)
    }

    init(browserJPEG: String, selection: UUID) throws {
        guard let data = Data(base64Encoded: browserJPEG), data.count <= 2 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier else { throw Failure.invalid }
        try self.init(source: source, selection: selection)
    }

    private init(source: CGImageSource, selection: UUID) throws {
        guard let type = CGImageSourceGetType(source),
              [UTType.jpeg, .png, .heic, .heif, .webP].contains(where: { $0.identifier == type as String }),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...32768).contains(w), (1...32768).contains(h), w*h <= 64_000_000 else { throw Failure.invalid }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                         kCGImageSourceCreateThumbnailWithTransform: true,
                                         kCGImageSourceThumbnailMaxPixelSize: 1536]
        let data = NSMutableData()
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.invalid }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length > 0 else { throw Failure.invalid }
        self.jpeg = data as Data
        self.selection = selection
    }

    enum Failure: Error { case invalid }

    func attach(to request: Data) throws -> Data {
        guard var body = try JSONSerialization.jsonObject(with: request) as? [String: Any],
              var messages = body["messages"] as? [[String: Any]], let last = messages.popLast(),
              last["role"] as? String == "user", let prompt = last["content"] as? String else { throw Failure.invalid }
        let parts: [[String: Any]] = [
            ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]],
            ["type": "text", "text": prompt]
        ]
        messages.append(["role": "user", "content": parts])
        body["messages"] = messages
        return try JSONSerialization.data(withJSONObject: body)
    }
}
