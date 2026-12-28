import Foundation
import Testing
import zlib
@testable import LotroKit

/// Builds small data files the way that the game's own are built.
struct DataFileBuilder {
    struct Entry { var policy: UInt32, id: UInt32, content: [UInt8], pieces = 0 }
    var bytes = [UInt8](repeating: 0, count: 0x400)
    var tables: [Int] = []
    /// Where each entry's record is, by ID.
    var records: [UInt32: Int] = [:]

    static func number(_ value: Int) -> [UInt8] { withUnsafeBytes(of: UInt32(value).littleEndian, Array.init) }
    mutating func set(_ value: Int, at place: Int) { bytes.replaceSubrange(place..<place + 4, with: Self.number(value)) }
    func get(_ place: Int) -> Int { bytes.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: place, as: UInt32.self)) } }

    static func packed(_ id: UInt32, _ content: [UInt8], pieces: Int = 0) -> Entry {
        var size = compressBound(UInt(content.count)), result = [UInt8](repeating: 0, count: Int(size))
        compress2(&result, &size, content, UInt(content.count), 6)
        return Entry(policy: 3, id: id, content: number(content.count) + result.prefix(Int(size)), pieces: pieces)
    }
    static func plain(_ id: UInt32, _ content: [UInt8] = [1, 2, 3]) -> Entry { Entry(policy: 2, id: id, content: number(Int(id)) + content) }

    /// Appends a table, and the tables below it first. Returns its place.
    mutating func add(_ entries: [Entry], below: [[Entry]] = []) -> Int {
        let children = below.map { add($0) }, table = bytes.count
        bytes += [UInt8](repeating: 0, count: 2460)
        tables.append(table)
        for (index, child) in children.enumerated() { set(2460, at: table + 8 + 8 * index); set(child, at: table + 12 + 8 * index) }
        set(entries.count, at: table + 504)
        for (index, entry) in entries.enumerated() {
            // Its content is split over a first block and as many pieces as it says.
            let part = entry.content.count / (entry.pieces + 1), first = entry.content.count - part * entry.pieces
            var list: [UInt8] = []
            for piece in 0..<entry.pieces {
                list += Self.number(part) + Self.number(bytes.count)
                bytes += entry.content[(first + piece * part)..<(first + (piece + 1) * part)]
            }
            let record = table + 508 + 32 * index, block = Self.number(entry.pieces) + [0, 0, 0, 0] + entry.content.prefix(first) + list
            for (field, value) in [Int(entry.policy), Int(entry.id), bytes.count, entry.content.count, 0, 1, block.count].enumerated() { set(value, at: record + 4 * field) }
            records[entry.id] = record
            bytes += block
        }
        return table
    }

    mutating func finish(root: Int) -> Data {
        set(0x5442, at: 0x140)
        set(256, at: 0x144)
        set(bytes.count, at: 0x148)
        set(root, at: 0x160)
        return Data(bytes)
    }

    static let text = [UInt8](String(repeating: "One ring to rule them all. ", count: 40).utf8)

    static func standard(_ seed: UInt8 = 0) -> DataFileBuilder {
        var file = DataFileBuilder()
        let root = file.add([packed(10, text + [seed]), plain(11), plain(0xffff_0005)], below: [
            [packed(1, text + [seed], pieces: 3)], [plain(2), packed(3, [])], [Entry(policy: 2, id: 4, content: [])], [packed(12, text)],
        ])
        _ = file.finish(root: root)
        return file
    }

    static func healthy(_ seed: UInt8 = 0) -> Data { Data(standard(seed).bytes) }
}

@Suite struct DataFileTests {
    let folder: TemporaryFolder
    init() throws { folder = try TemporaryFolder() }

    func check(_ bytes: some Sequence<UInt8>) throws -> DataFileReader.Summary {
        let file = folder.url.appending(path: "client_\(UUID().uuidString).dat")
        try Data(bytes).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try DataFileReader.check(file)
    }

    func damage(_ change: (inout DataFileBuilder) -> Void) -> DataFileDamage? {
        var file = DataFileBuilder.standard()
        change(&file)
        do { _ = try check(file.bytes) } catch { return error as? DataFileDamage }
        return nil
    }

    @Test func aHealthyFileHasNothingWrongWithIt() throws {
        let summary = try check(DataFileBuilder.healthy())
        #expect(summary.entries == 8 && summary.plain == 2 && summary.plainWithID == 2)
        #expect(summary.checked > 0 && summary.checked < summary.size)
    }

    @Test func itReportsEverythingAsRead() throws {
        let data = DataFileBuilder.healthy()
        try data.write(to: folder.url.appending(path: "client_x.dat"))
        var last = 0
        _ = try DataFileReader.check(folder.url.appending(path: "client_x.dat")) { last = $0 }
        #expect(last == data.count)
    }

    /// More than the reader keeps at a time, packed and unpacked, in one block and in pieces.
    @Test(arguments: [0, 1, 7]) func aBigEntryIsReadInParts(pieces: Int) throws {
        var random = SystemRandomNumberGenerator(), file = DataFileBuilder()
        let content = (0..<400_000).flatMap { _ in withUnsafeBytes(of: random.next(), Array.init) }
        let root = file.add([DataFileBuilder.packed(1, content, pieces: pieces), DataFileBuilder.packed(2, [UInt8](repeating: 0, count: 5_000_000)), DataFileBuilder.plain(3, content)])
        #expect(try check(file.finish(root: root)).entries == 3)
        file.bytes[file.get(file.records[1]! + 8) + 2_000_00] ^= 1
        #expect(throws: DataFileDamage.entry(1)) { try check(file.bytes) }
    }

    @Test func aWrongHeaderIsNoticed() {
        #expect(damage { $0.set(0, at: 0x140) } == .header)
        #expect(damage { $0.bytes = [] } == .header)
        #expect(damage { $0.bytes = Array($0.bytes.prefix(0x163)) } == .header)
        #expect(damage { $0.bytes.replaceSubrange(0..<0x400, with: repeatElement(0, count: 0x400)) } == .header)
    }

    @Test func aFileThatIsCutOffIsNoticed() {
        #expect(damage { $0.bytes.removeLast() } == .length)
        #expect(damage { $0.bytes += [0] } == .length)
        // Even if the header fits.
        #expect(damage { $0.bytes.removeLast(300); $0.set($0.bytes.count, at: 0x148) } != nil)
    }

    @Test func aBrokenTableIsNoticed() {
        #expect(damage { $0.set(0, at: 0x160) } == .table)
        #expect(damage { $0.set($0.bytes.count - 100, at: 0x160) } == .table)
        #expect(damage { $0.set(0xffff_ffff, at: 0x160) } == .table)
        #expect(damage { file in for index in 0x400..<file.bytes.count { file.bytes[index] = 0 } } == .table)
        #expect(damage { $0.set(62, at: $0.tables[0] + 504) } == .table)
        #expect(damage { $0.set(0xffff_ffff, at: $0.tables[0] + 504) } == .table)
        #expect(damage { $0.set(0, at: $0.tables[4] + 12 + 8) } == .table)
    }

    @Test func tablesInACircleEnd() {
        #expect(damage { $0.set($0.tables[4], at: $0.tables[0] + 12) } == .table)
        #expect(damage { $0.set($0.tables[0], at: $0.tables[0] + 12) } == .table)
        #expect(damage { $0.set($0.tables[0], at: $0.tables[4] + 12 + 8) } == .table)
    }

    @Test func aBrokenEntryIsNoticed() {
        for field in [2, 3, 6] { #expect(damage { $0.set(0xffff_ffff, at: $0.records[10]! + 4 * field) } != nil, "field \(field)") }
        #expect(damage { $0.set(4, at: $0.records[10]! + 24) } == .entry(10))
        // The number of pieces, and where the first one is.
        #expect(damage { $0.set(0xffff_ffff, at: $0.get($0.records[1]! + 8)) } == .entry(1))
        #expect(damage { $0.set(2, at: $0.get($0.records[1]! + 8)) } == .entry(1))
        #expect(damage { file in
            let record = file.records[1]!, end = file.get(record + 8) + file.get(record + 24)
            file.set(0xffff_fff0, at: end - 4)
        } == .entry(1))
    }

    /// This is what the checksum is for.
    @Test(arguments: [1, 3, 10, 12] as [UInt32]) func aSingleWrongBitInACompressedEntryIsNoticed(id: UInt32) {
        for (place, bit) in [(8, 1), (12, 1), (14, 4), (-1, 1), (-2, 128)] as [(Int, UInt8)] {
            #expect(damage { file in
                let record = file.records[id]!, start = file.get(record + 8), pieces = file.get(start)
                file.bytes[place < 0 ? start + file.get(record + 24) - 8 * pieces + place : start + place] ^= bit
            } == .entry(id), "\(place)")
        }
    }

    /// The promised length doesn't decide how much memory is taken, or how long it goes on.
    @Test func anEntryThatUnpacksToMoreThanItSaysIsStopped() throws {
        var file = DataFileBuilder(), bomb = DataFileBuilder.packed(1, [UInt8](repeating: 0, count: 50_000_000))
        bomb.content.replaceSubrange(0..<4, with: DataFileBuilder.number(100))
        let root = file.add([bomb])
        #expect(throws: DataFileDamage.entry(1)) { try check(file.finish(root: root)) }
        bomb.content.replaceSubrange(0..<4, with: DataFileBuilder.number(0xffff_ffff))
        var other = DataFileBuilder()
        let otherRoot = other.add([bomb])
        #expect(throws: DataFileDamage.entry(1)) { try check(other.finish(root: otherRoot)) }
    }

    @Test func entriesThatOverlapDoNotTakeForever() {
        #expect(damage { file in
            for table in file.tables {
                file.set(61, at: table + 504)
                for index in 0..<61 { for (field, value) in [2, index + 20, 0x400, file.bytes.count - 0x500, 0, 1, file.bytes.count - 0x400].enumerated() { file.set(value, at: table + 508 + 32 * index + 4 * field) } }
            }
        } != nil)
    }

    /// Without a checksum, only most of them being wrong means something. In `client_anim.dat`, which has compressed entries too, not even that does.
    @Test func mostUncompressedEntriesHaveToStartWithTheirIDs() throws {
        func file(wrong: Int, besideCompressed: Bool = false) -> Data {
            var file = DataFileBuilder()
            let root = file.add((1...40).map { id in
                var entry = DataFileBuilder.plain(UInt32(id))
                if id <= wrong { entry.content[0] = 0xee }
                return entry
            } + (besideCompressed ? [DataFileBuilder.packed(50, DataFileBuilder.text)] : []))
            return file.finish(root: root)
        }
        #expect(try check(file(wrong: 0)).plainWithID == 40)
        #expect(try check(file(wrong: 30)).plainWithID == 10)
        #expect(throws: DataFileDamage.contents) { try check(file(wrong: 31)) }
        #expect(try check(file(wrong: 40, besideCompressed: true)).plainWithID == 0)
    }

    @Test func whatIsNotAFileCannotBeRead() throws {
        #expect(throws: DataFileDamage.unreadable(errno: ENOENT)) { try DataFileReader.check(folder.url.appending(path: "none.dat")) }
        #expect(throws: DataFileDamage.unreadable(errno: 0)) { try DataFileReader.check(folder.url) }
    }

    /// Whatever is in a file, the reader ends and never touches anything outside of it.
    @Test func garbageNeverDoesHarm() throws {
        var random = SplitMix(state: 42)
        let healthy = DataFileBuilder.standard()
        for round in 0..<3000 {
            var bytes = healthy.bytes
            switch round % 5 {
            case 0: // Nothing but noise, with a header that gets it read.
                for index in bytes.indices { bytes[index] = UInt8(truncatingIfNeeded: random.next()) }
                var file = DataFileBuilder(bytes: bytes)
                _ = file.finish(root: healthy.tables[4])
                file.set(Int(random.next() % 62), at: healthy.tables[4] + 504)
                bytes = file.bytes
            case 1: // A few wrong bytes, most of them in the tables.
                for _ in 0..<(1 + random.next() % 8) {
                    let place = random.next() % 4 == 0 ? Int(random.next() % UInt64(bytes.count)) : healthy.tables[Int(random.next() % 5)] + Int(random.next() % 900)
                    bytes[place] = UInt8(truncatingIfNeeded: random.next())
                }
            case 2: // A field that points somewhere believable.
                var file = healthy
                for _ in 0..<3 { file.set(Int(random.next() % UInt64(bytes.count + 100)), at: healthy.tables[Int(random.next() % 5)] + 4 * Int(random.next() % 200)) }
                bytes = file.bytes
            case 3: // Cut off, with a header that fits.
                var file = DataFileBuilder(bytes: Array(bytes.prefix(0x164 + Int(random.next() % UInt64(bytes.count - 0x164)))))
                file.set(file.bytes.count, at: 0x148)
                bytes = file.bytes
            default: // A block of zeros, as after a crash.
                let start = Int(random.next() % UInt64(bytes.count))
                for index in start..<min(bytes.count, start + 4096) { bytes[index] = 0 }
            }
            do { _ = try check(bytes) } catch is DataFileDamage {}
        }
    }

    @Test func aFileThatShrinksWhileItIsReadIsDamagedNotACrash() throws {
        var file = DataFileBuilder(), random = SplitMix(state: 1)
        let entries = (1...20).map { DataFileBuilder.plain($0, (0..<250_000).flatMap { _ in withUnsafeBytes(of: random.next(), Array.init) }) }
        let root = file.add(entries), url = folder.url.appending(path: "client_x.dat")
        try file.finish(root: root).write(to: url)
        #expect(throws: DataFileDamage.length) { try DataFileReader.check(url) { _ in truncate(url.path, 1_000_000) } }
    }

    @Test func itCanBeCancelled() async throws {
        let url = folder.url.appending(path: "client_x.dat")
        try DataFileBuilder.healthy().write(to: url)
        let work = Task {
            while !Task.isCancelled { await Task.yield() }
            _ = try DataFileReader.check(url)
        }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
    }
}

/// The same numbers every time.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var z = state
        z = (z ^ (z >> 30)) &* 0xbf58_476d_1ce4_e5b9
        z = (z ^ (z >> 27)) &* 0x94d0_49bb_1331_11eb
        return z ^ (z >> 31)
    }
}
