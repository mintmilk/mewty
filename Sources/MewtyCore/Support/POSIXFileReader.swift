import Darwin
import Foundation

/// Bounded, zero-full-load POSIX file reading utilities shared across log adapters,
/// transcript readers, and Git metadata readers to stay strictly within Mewty's memory ceiling.
internal enum POSIXFileReader {
    /// Reads up to `maxBytes` from the end of a regular file without loading the entire file
    /// into memory. When `dropLeadingPartialLine` is `true` and reading starts mid-file, skips
    /// bytes through the first `0x0A` newline so callers never decode a bisected UTF-8 sequence
    /// or a truncated first line.
    static func readTail(
        atPath path: String,
        maxBytes: Int,
        dropLeadingPartialLine: Bool = true
    ) -> Data? {
        guard maxBytes > 0 else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0
        else { return nil }

        let fileSize = UInt64(st.st_size)
        let maxUInt64 = UInt64(maxBytes)
        let readLength = Int(min(fileSize, maxUInt64))
        let startOffset = fileSize - UInt64(readLength)
        if startOffset > 0 {
            guard Darwin.lseek(fd, off_t(startOffset), SEEK_SET) >= 0 else { return nil }
        }

        guard var buffer = readExact(fd: fd, byteCount: readLength), !buffer.isEmpty else {
            return nil
        }

        if dropLeadingPartialLine, startOffset > 0 {
            guard let firstNL = buffer.firstIndex(of: 0x0A) else { return nil }
            let nextIndex = buffer.index(after: firstNL)
            guard nextIndex < buffer.endIndex else { return nil }
            buffer = Data(buffer[nextIndex...])
        }
        return buffer
    }

    /// Reads a complete regular file only if its size does not exceed `maxBytes`, returning
    /// both its bytes and kernel modification timestamp (`st_mtimespec`).
    static func readBounded(
        atPath path: String,
        maxBytes: Int
    ) -> (data: Data, mtime: Date, exceededLimit: Bool)? {
        guard maxBytes > 0 else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0
        else { return nil }

        let mtime = Date(
            timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000.0
        )

        if st.st_size > off_t(maxBytes) {
            return (Data(), mtime, true)
        }

        let fileSize = Int(st.st_size)
        guard let data = readExact(fd: fd, byteCount: fileSize), !data.isEmpty else {
            return nil
        }
        return (data, mtime, false)
    }

    /// Reads up to `maxBytes` from offset 0 of a regular file without loading the full file into memory.
    static func readPrefix(
        atPath path: String,
        maxBytes: Int
    ) -> Data? {
        guard maxBytes > 0 else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0
        else { return nil }

        let readLength = Int(min(UInt64(st.st_size), UInt64(maxBytes)))
        return readExact(fd: fd, byteCount: readLength)
    }

    /// Streams from offset 0 in small chunks up to the first `0x0A` newline (or `maxBytes`),
    /// avoiding mid-JSON truncation when a file's header line exceeds 8KB.
    static func readFirstLine(
        atPath path: String,
        maxBytes: Int = 256 * 1024,
        chunkSize: Int = 8 * 1024
    ) -> Data? {
        guard maxBytes > 0 else { return nil }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0
        else { return nil }

        var result = Data()
        let effectiveChunk = max(1024, min(chunkSize, maxBytes))
        var chunk = [UInt8](repeating: 0, count: effectiveChunk)

        while result.count < maxBytes {
            let remaining = min(chunk.count, maxBytes - result.count)
            let n = Darwin.read(fd, &chunk, remaining)
            if n > 0 {
                let slice = chunk[0 ..< n]
                if let nlIdx = slice.firstIndex(of: 0x0A) {
                    result.append(contentsOf: slice[slice.startIndex ..< nlIdx])
                    if result.last == 0x0D {
                        result.removeLast()
                    }
                    return result
                }
                result.append(contentsOf: slice)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        if result.last == 0x0D {
            result.removeLast()
        }
        return result.isEmpty ? nil : result
    }

    private static func readExact(fd: Int32, byteCount: Int) -> Data? {
        var buffer = Data(count: byteCount)
        var totalRead = 0
        let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return false }
            while totalRead < byteCount {
                let n = Darwin.read(fd, base.advanced(by: totalRead), byteCount - totalRead)
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard ok, totalRead > 0 else { return nil }
        if totalRead < byteCount {
            buffer.count = totalRead
        }
        return buffer
    }
}
