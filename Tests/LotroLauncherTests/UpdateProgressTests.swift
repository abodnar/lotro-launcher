import Testing
@testable import LotroKit
@testable import LotroLauncher

@MainActor @Suite struct UpdateProgressTests {
    func view(_ change: (inout PatchProgress) -> Void) -> UpdateProgressView {
        var progress = PatchProgress()
        change(&progress)
        return UpdateProgressView(progress: progress)
    }

    @Test func programFiles() {
        let view = view { ($0.filesDone, $0.filesTotal) = (2, 12) }
        #expect(view.fraction == 2.0 / 12)
        #expect(view.detail == "File 3 of 12")
    }

    /// The patcher prepares first, which is quick, then downloads.
    @Test func preparingGameData() {
        let view = view { ($0.dataPatches, $0.stepsDone, $0.stepsTotal, $0.bytesTotal) = (40, 4, 10, 1_200_000_000) }
        #expect(view.fraction == 0.4)
        #expect(view.detail == "Preparing game data, step 5 of 10, \(bytes: 1_200_000_000) to download")
    }

    @Test func downloadingGameData() {
        let view = view { ($0.dataPatches, $0.dataDownloaded, $0.stepsDone, $0.stepsTotal, $0.bytesTotal) = (40, 13, 10, 10, 1_200_000_000) }
        #expect(view.fraction == 13.0 / 40)
        #expect(view.detail == "Downloading game data, step 14 of 40, \(bytes: 1_200_000_000) to download")
    }

    /// The bar moves without filling when the patcher's output doesn't say how far along it is.
    @Test func gameDataWithoutSigns() {
        for view in [view { $0.dataPatches = 40 }, view { ($0.dataPatches, $0.stepsDone, $0.stepsTotal) = (40, 12, 10) }] {
            #expect(view.fraction == nil)
            #expect(view.detail == "Updating game data")
        }
    }

    @Test func finishingGameData() {
        let view = view { ($0.dataPatches, $0.dataDownloaded, $0.stepsDone, $0.stepsTotal, $0.bytesTotal) = (40, 40, 10, 10, 5) }
        #expect(view.fraction == nil)
        #expect(view.detail == "Finishing")
    }

    @Test func finishing() {
        let view = view { ($0.filesDone, $0.filesTotal) = (12, 12) }
        #expect(view.fraction == nil)
        #expect(view.detail == "Finishing")
    }
}
