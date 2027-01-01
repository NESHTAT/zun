import Foundation

enum ChatFrame {
    static let limit = 256 * 1024

    // Foundation's .lines splits JSON strings at NEL, LS and PS. Only LF
    // completes a packet; clean EOF is allowed between packets in CLI chat.
    static func read<T: Decodable>(_ type: T.Type, from source: FileHandle.AsyncBytes.Iterator) async throws
        -> (T, FileHandle.AsyncBytes.Iterator)? {
        var iterator = source
        var frame = Data()
        while let byte = try await iterator.next() {
            if byte == 10 {
                return (try JSONDecoder().decode(type, from: frame), iterator)
            }
            // Reserve one byte for LF. Overflow loses input synchronization.
            guard frame.count < limit - 1 else { throw URLError(.cannotDecodeContentData) }
            frame.append(byte)
        }
        guard frame.isEmpty else { throw URLError(.networkConnectionLost) }
        return nil
    }
}
