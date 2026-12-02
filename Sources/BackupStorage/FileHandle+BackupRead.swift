import Foundation

extension FileHandle {
    /// Releases Foundation's temporary read buffers during long synchronous scans.
    func readBlock(upToCount count: Int) throws -> Data? {
        try autoreleasepool { try read(upToCount: count) }
    }
}
