import CoreGraphics
import Testing
@testable import LotroLauncher

/// SSG puts each new banner at the same address, and the window may stay open for days.
@MainActor @Suite struct BannerTests {
    func picture(_ width: Int) -> CGImage {
        CGContext(data: nil, width: width, height: 1, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    }

    @Test func aNewBannerAppearsWithinTheHour() async {
        // The third can't be loaded, so the second stays and is soon asked for again.
        var answers = [picture(1), picture(2), nil, picture(3)], shown: [Int] = [], pauses: [Duration] = []
        await BannerView.keepCurrent(load: { answers.removeFirst() }, show: { shown.append($0.width) }) {
            pauses.append($0)
            if answers.isEmpty { throw CancellationError() }
        }
        #expect(shown == [1, 2, 3])
        #expect(pauses == [.seconds(3600), .seconds(3600), .seconds(300), .seconds(3600)])
    }

    /// The address changes with the language and the server, and what's still on its way belongs to the old one.
    @Test func aBannerThatComesTooLateIsNotShown() async {
        var loads = 0, shown = 0
        let task = Task {
            await BannerView.keepCurrent(load: {
                loads += 1
                withUnsafeCurrentTask { $0?.cancel() }
                return picture(1)
            }, show: { _ in shown += 1 }) { _ in }
        }
        await task.value
        #expect(loads == 1 && shown == 0)
    }
}
