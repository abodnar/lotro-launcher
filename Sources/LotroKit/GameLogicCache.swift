import Foundation

/// Reads the game's logic file so macOS keeps it in memory, which can shorten the game's first load.
/// Returns the number of bytes read. A missing file or a failure is harmless.
@discardableResult
public func warmGameLogic(in gameFolder: URL) async -> Int {
    let reading = Task.detached(priority: .utility) {
        guard let file = try? FileHandle(forReadingFrom: gameFolder.appending(path: "client_gamelogic.dat")) else { return 0 }
        var total = 0
        while !Task.isCancelled {
            let count = autoreleasepool { (try? file.read(upToCount: 4 << 20))?.count ?? 0 }
            if count == 0 { break }
            total += count
        }
        return total
    }
    return await withTaskCancellationHandler { await reading.value } onCancel: { reading.cancel() }
}
