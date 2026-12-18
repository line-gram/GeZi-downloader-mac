import Darwin
import Foundation

public enum FileWriterError: Error, LocalizedError {
    case openFailed(String, Int32)
    case writeFailed(Int32)
    case syncFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let path, let err):
            return "无法打开目标文件 \(path)：\(String(cString: strerror(err)))"
        case .writeFailed(let err):
            return "写入磁盘失败：\(String(cString: strerror(err)))"
        case .syncFailed(let err):
            return "磁盘刷盘失败：\(String(cString: strerror(err)))"
        }
    }
}

/// Thread-safe, actor-isolated single-file writer using POSIX `pwrite` + pooled write coalescing.
/// Guarantees `flushAndSync()` writes all buffered slices and calls `fsync()` before returning.
public actor CoalescedFileWriter {
    private struct BufferedSlice {
        let offset: Int64
        let data: Data
    }

    private var fd: Int32 = -1
    private let filePath: String
    private var pending: [BufferedSlice] = []
    private var pendingBytes: Int = 0
    private let maxBufferedBytes: Int
    private var isClosed = false

    public init(filePath: String, expectedSize: Int64, maxBufferedBytes: Int = 4 * 1024 * 1024) throws {
        self.filePath = filePath
        self.maxBufferedBytes = max(512 * 1024, maxBufferedBytes)

        let dir = (filePath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let opened = Darwin.open(filePath, O_RDWR | O_CREAT, 0o644)
        guard opened >= 0 else {
            throw FileWriterError.openFailed(filePath, errno)
        }
        self.fd = opened

        if expectedSize > 0 {
            var st = stat()
            if fstat(opened, &st) == 0 && st.st_size < expectedSize {
                _ = ftruncate(opened, off_t(expectedSize))
            }
        }
    }

    deinit {
        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    public func write(offset: Int64, data: Data) throws {
        guard !isClosed, fd >= 0, !data.isEmpty else { return }
        pending.append(BufferedSlice(offset: offset, data: data))
        pendingBytes += data.count
        if pendingBytes >= maxBufferedBytes {
            try drainPending()
        }
    }

    public func flushAndSync() throws {
        guard !isClosed, fd >= 0 else { return }
        try drainPending()
        if Darwin.fsync(fd) != 0 {
            throw FileWriterError.syncFailed(errno)
        }
    }

    public func close() throws {
        guard !isClosed else { return }
        try? flushAndSync()
        if fd >= 0 {
            Darwin.close(fd)
            fd = -1
        }
        isClosed = true
    }

    private func drainPending() throws {
        guard !pending.isEmpty, fd >= 0 else { return }
        // Sort by offset to minimize HDD head seeks when draining coalesced batches
        let sorted = pending.sorted { $0.offset < $1.offset }
        pending.removeAll(keepingCapacity: true)
        pendingBytes = 0

        // Coalesce contiguous slices up to 4MB chunks
        var batchOffset: Int64 = -1
        var batchData = Data()
        batchData.reserveCapacity(min(4 * 1024 * 1024, maxBufferedBytes))

        func commitBatch() throws {
            guard batchOffset >= 0, !batchData.isEmpty else { return }
            try writeExact(offset: batchOffset, data: batchData)
            batchData.removeAll(keepingCapacity: true)
            batchOffset = -1
        }

        for slice in sorted {
            if batchOffset >= 0 && slice.offset == batchOffset + Int64(batchData.count) && (batchData.count + slice.data.count) <= 4 * 1024 * 1024 {
                batchData.append(slice.data)
            } else {
                try commitBatch()
                batchOffset = slice.offset
                batchData.append(slice.data)
            }
        }
        try commitBatch()
    }

    private func writeExact(offset: Int64, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < data.count {
                let ptr = base.advanced(by: totalWritten)
                let remaining = data.count - totalWritten
                let n = Darwin.pwrite(fd, ptr, remaining, off_t(offset + Int64(totalWritten)))
                if n < 0 {
                    if errno == EINTR { continue }
                    throw FileWriterError.writeFailed(errno)
                }
                totalWritten += n
            }
        }
    }
}
