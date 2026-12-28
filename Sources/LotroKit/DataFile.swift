import Foundation
import zlib

/// Why one of the game's data files counts as damaged. Only the log says it.
enum DataFileDamage: Error, Equatable {
    case unreadable(errno: Int32), header, length, table, entry(UInt32), contents
}

/// Reads one of the game's data files from start to end and throws at the first thing that's wrong with it.
/// How the files are built is in `docs/how-lotro-works.md`. Nothing in the file is believed before it's checked, because any of it may be damaged.
///
/// It reads instead of mapping the file: a mapped file that shrinks, or a disk that fails, would end the app.
final class DataFileReader {
    /// What's in a file that's in order. Only compressed entries have a checksum.
    struct Summary: Equatable {
        var entries = 0, plain = 0, plainWithID = 0
        /// Tables below the first one with nothing in them. Whether a file that's in order can have any isn't known, so they don't count as damage.
        var emptyTables = 0
        /// In bytes, with only the compressed ones in the second.
        var size = 0, checked = 0
    }

    private static let tableSize = 2460, longestTable = 61, mostPieces = 65536
    private static let bufferSize = 1 << 20

    private let descriptor: Int32, length: Int
    private let onRead: (Int) -> Void
    private var summary = Summary(), read = 0, reported = 0
    /// What was read last, and where in the file it starts.
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16), unpacked = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 16)
    private var buffered = 0..<0
    /// zlib wants it to stay in one place.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)

    /// `onRead` gets how much of the file is done, in bytes.
    static func check(_ file: URL, onRead: (Int) -> Void = { _ in }) throws -> Summary {
        try withoutActuallyEscaping(onRead) { onRead in
            let reader = try DataFileReader(file, onRead)
            try reader.checkEverything()
            onRead(reader.length)
            return reader.summary
        }
    }

    private init(_ file: URL, _ onRead: @escaping (Int) -> Void) throws {
        self.onRead = onRead
        stream.initialize(to: z_stream())
        descriptor = open(file.path, O_RDONLY | O_CLOEXEC)
        let problem = descriptor < 0 ? errno : 0
        var info = stat()
        length = problem == 0 && fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG ? Int(info.st_size) : -1
        guard length >= 0 else { throw DataFileDamage.unreadable(errno: problem) }
        guard inflateInit_(stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw CocoaError(.featureUnsupported) }
    }

    deinit {
        inflateEnd(stream)
        stream.deallocate()
        if descriptor >= 0 { close(descriptor) }
        buffer.deallocate()
        unpacked.deallocate()
    }

    private func checkEverything() throws {
        guard length >= 0x164 else { throw DataFileDamage.header }
        let header = try bytes(at: 0x140, 0x24)
        guard number(header, 0) == 0x5442 else { throw DataFileDamage.header }
        guard number(header, 8) == length else { throw DataFileDamage.length }
        // Tables don't overlap, so there can't be more of them than fit. Each is read once, which also ends any circle.
        var waiting = [number(header, 0x20)], known = Set(waiting)
        while let place = waiting.popLast() {
            try Task.checkCancellation()
            guard place > 0, place + Self.tableSize <= length, known.count <= length / Self.tableSize else { throw DataFileDamage.table }
            let table = try bytes(at: place, Self.tableSize), count = number(table, 504)
            guard count <= Self.longestTable else { throw DataFileDamage.table }
            if count == 0 { summary.emptyTables += 1 }
            if number(table, 12) != 0 {
                for index in 0...count {
                    let below = number(table, 12 + 8 * index)
                    guard known.insert(below).inserted else { throw DataFileDamage.table }
                    waiting.append(below)
                }
            }
            let entries = (0..<count).map { index in
                func field(_ position: Int) -> Int { number(table, 508 + 32 * index + 4 * position) }
                return Entry(isCompressed: field(0) & 1 == 1, id: UInt32(field(1)), place: field(2), size: field(3), firstBlock: field(6))
            }
            for entry in entries.sorted(by: { $0.place < $1.place }) { try check(entry) }
        }
        // Zeros in the place of the first table look like a file without anything in it.
        guard summary.entries > 0 else { throw DataFileDamage.table }
        // Where nothing has a checksum, at least three quarters of the entries started with their ID in December 2026. A single one says nothing.
        // Beside compressed entries, not even most of them do: `client_anim.dat` is in order without.
        guard summary.checked > 0 || summary.plain < 20 || summary.plainWithID * 4 >= summary.plain else { throw DataFileDamage.contents }
    }

    private struct Entry { let isCompressed: Bool, id: UInt32, place, size, firstBlock: Int }

    private func check(_ entry: Entry) throws {
        let damage = DataFileDamage.entry(entry.id)
        summary.entries += 1
        guard entry.firstBlock >= 8, entry.place + entry.firstBlock <= length else { throw damage }
        // Entries don't overlap either, so together they can't be longer than the file.
        summary.size += entry.size
        guard summary.size <= length else { throw DataFileDamage.table }

        let pieceCount = number(try bytes(at: entry.place, min(entry.firstBlock, Self.bufferSize)), 0)
        var pieces = [(place: entry.place + 8, size: entry.size)]
        if pieceCount > 0 {
            let listSize = 8 * pieceCount
            guard pieceCount <= Self.mostPieces, listSize + 8 <= entry.firstBlock else { throw damage }
            let list = try bytes(at: entry.place + entry.firstBlock - listSize, listSize)
            pieces[0].size = entry.firstBlock - 8 - listSize
            pieces += (0..<pieceCount).map { (number(list, 8 * $0 + 4), number(list, 8 * $0)) }
        }

        var left = entry.size, start: [UInt8] = [], unpackedSize = 0, isDone = false
        inflateReset(stream)
        for piece in pieces where left > 0 {
            let end = piece.place + min(piece.size, left)
            guard end <= length else { throw damage }
            left -= end - piece.place
            var place = piece.place
            while place < end {
                try Task.checkCancellation()
                var part = UnsafeRawBufferPointer(rebasing: try bytes(at: place, min(end - place, Self.bufferSize))[...])
                place += part.count
                advance(by: part.count)
                let missing = min(4 - start.count, part.count)
                start += part.prefix(missing)
                part = UnsafeRawBufferPointer(rebasing: part.dropFirst(missing))
                guard entry.isCompressed, !isDone, start.count == 4 else { continue }
                isDone = try inflate(part, adding: &unpackedSize, upTo: number(start), or: damage)
            }
        }
        guard left == 0 else { throw damage }
        if entry.isCompressed, entry.size > 0 {
            guard isDone, unpackedSize == number(start) else { throw damage }
            summary.checked += entry.size
        } else if entry.id < 0xffff_0000, start.count == 4 {
            summary.plain += 1
            if number(start) == entry.id { summary.plainWithID += 1 }
        }
    }

    /// Unpacks a part and throws the result away. Returns whether that was the end, where zlib has compared the checksum.
    private func inflate(_ part: UnsafeRawBufferPointer, adding size: inout Int, upTo limit: Int, or damage: DataFileDamage) throws -> Bool {
        stream.pointee.next_in = UnsafeMutablePointer(mutating: part.assumingMemoryBound(to: UInt8.self).baseAddress)
        stream.pointee.avail_in = UInt32(part.count)
        while true {
            try Task.checkCancellation()
            stream.pointee.next_out = unpacked.assumingMemoryBound(to: UInt8.self).baseAddress
            stream.pointee.avail_out = UInt32(unpacked.count)
            let result = zlib.inflate(stream, Z_NO_FLUSH)
            size += unpacked.count - Int(stream.pointee.avail_out)
            guard size <= limit else { throw damage }
            switch result {
            case Z_STREAM_END: return true
            // It wants more, unless it only ran out of room for the result.
            case Z_OK where stream.pointee.avail_out > 0, Z_BUF_ERROR: return false
            case Z_OK: continue
            default: throw damage
            }
        }
    }

    // MARK: Reading

    private func advance(by count: Int) {
        read += count
        guard read - reported >= 8 << 20 else { return }
        reported = read
        onRead(min(read, length))
    }

    /// Stays valid until the next call. `count` is never more than fits in the buffer.
    private func bytes(at place: Int, _ count: Int) throws -> UnsafeRawBufferPointer {
        if place < buffered.lowerBound || place + count > buffered.upperBound {
            buffered = 0..<0
            var done = 0
            while done < count {
                let got = pread(descriptor, buffer.baseAddress! + done, count - done, off_t(place + done))
                if got < 0, errno == EINTR { continue }
                guard got >= 0 else { throw DataFileDamage.unreadable(errno: errno) }
                // It got shorter in the meantime.
                guard got > 0 else { throw DataFileDamage.length }
                done += got
            }
            buffered = place..<place + count
        }
        return UnsafeRawBufferPointer(rebasing: buffer[place - buffered.lowerBound ..< place - buffered.lowerBound + count])
    }

    private func number(_ bytes: UnsafeRawBufferPointer, _ place: Int) -> Int { Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: place, as: UInt32.self))) }
    private func number(_ bytes: [UInt8]) -> Int { bytes.withUnsafeBytes { number($0, 0) } }
}

/// What `lotro-probe` prints about a data file.
public func describeDataFile(_ file: URL) -> String {
    do {
        let found = try DataFileReader.check(file)
        return "in order, \(found.entries) entries, \(100 * found.checked / max(found.size, 1))% of \(found.size) bytes with a checksum, \(found.plainWithID) of \(found.plain) others start with their ID, \(found.emptyTables) empty tables"
    } catch { return "DAMAGED: \(error)" }
}
