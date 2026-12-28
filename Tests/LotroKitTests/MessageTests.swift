import Foundation
import Testing
@testable import LotroKit

@Suite struct MessageTests {
    @Test func isEnglishWithoutATranslation() {
        let world = "Peregrin [RP]"
        #expect(Message("\(world) is down").shown == "Peregrin [RP] is down")
    }

    @Test(arguments: [("de", "Peregrin [RP] ist offline"), ("fr", "Peregrin [RP] est hors ligne")]) func isShownInAnotherLanguageButLoggedInEnglish(language: String, shown: String) throws {
        let message: Message = try translated(into: language) { "\("Peregrin [RP]") is down" }
        #expect(message.shown == shown)
        #expect(message.english == "Peregrin [RP] is down" && "\(message)" == message.english)
    }

    @Test func messagesInsideOthersKeepBothLanguages() throws {
        let inner: Message = try translated(into: "de") { "A download failed. LOTRO's servers may be having trouble." }
        let message: Message = try translated(into: "de") { "The backup couldn't be restored. \(inner)" }
        #expect(message.shown == "Das Backup konnte nicht wiederhergestellt werden. " + inner.shown && inner.shown != inner.english)
        #expect(message.english == "The backup couldn't be restored. A download failed. LOTRO's servers may be having trouble.")
    }

    @Test func languagesNumbersAndSizesFollowToo() throws {
        let language: Message = try translated(into: "fr") { "LOTRO's patcher didn't change the game to \(GameLanguage.german)." }
        #expect(language.shown.contains("en allemand") && language.english.hasSuffix("the game to German."))
        let numbers: Message = "\(12345) and \(bytes: 1_200_000_000)"
        #expect(numbers.shown == "\(12345.formatted()) and \(1_200_000_000.formatted(.byteCount(style: .file)))")
        #expect(numbers.english == "12345 and 1.2 GB")
    }

    /// Whatever a server or a file is called, it isn't read as a pattern.
    @Test func textFromElsewhereStaysAsItIs() throws {
        let message: Message = try translated(into: "de") { "LOTRO's patcher reported a problem: \("100% %@ %d")" }
        #expect(message.shown.hasSuffix("100% %@ %d") && message.english.hasSuffix("100% %@ %d"))
        #expect(Message(verbatim: "50% %@").shown == "50% %@")
    }

    /// macOS describes its errors in the Mac's language, so the log has their names instead.
    @Test func errorsAreNamedInTheLog() {
        let missing = Message(CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/a", NSUnderlyingErrorKey: POSIXError(.ENOENT)]))
        #expect(missing.shown == CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: "/a", NSUnderlyingErrorKey: POSIXError(.ENOENT)]).localizedDescription)
        #expect(missing.english == "NSCocoaErrorDomain 4, /a, NSPOSIXErrorDomain 2")
        #expect(Message(URLError(.timedOut)).english == "NSURLErrorDomain -1001")
        #expect(Message(BackupError.busy).english == "busy")
        #expect(Message(errno: ENOSPC).english == "No space left on device")
    }

    @Test func aFailureIsLoggedInEnglish() throws {
        let outcome = try translated(into: "de") { PatchOutcome.failed("The patcher stopped before it finished.") }
        #expect("\(outcome)" == #"failed("The patcher stopped before it finished.")"#)
    }
}
