import XCTest
@testable import ArchiveCore

final class ParserTests: XCTestCase {
    func testParsesNewFormatAndPreservesBytes() {
        let data = zoomExport([A, Msg("22:02:00", "Bob", "psst", to: "Alice", dm: true), C])
        let recs = ChatParser.parse(data)
        XCTAssertEqual(recs.count, 3)
        XCTAssertEqual(recs[0].sender, "Alice")
        XCTAssertEqual(recs[0].recipient, "Everyone")
        XCTAssertEqual(recs[0].messageText, "Hello everyone")
        XCTAssertTrue(recs[1].isDirect)
        XCTAssertEqual(recs[1].recipient, "Alice")
        XCTAssertEqual(recs.reduce(Data()) { $0 + $1.raw }, data, "records must concatenate back to the exact original bytes")
    }

    func testParsesLegacyFormat() {
        let text = "03:21:18 From Socal_ to Everyone:\r\n\thigh hi\n03:22:04 From Happy to Karen(Direct Message):\r\n\tHello!!\n"
        let recs = ChatParser.parse(Data(text.utf8))
        XCTAssertEqual(recs.count, 2)
        XCTAssertTrue(recs[1].isDirect)
        XCTAssertEqual(recs[1].recipient, "Karen")
        XCTAssertEqual(recs[1].messageText, "Hello!!")
    }

    func testHeaderLookalikeInsideBodyIsNotARecord() {
        let m = Msg("22:01:00", "Alice", "quoting:", extra: ["22:00:00 From Mallory to Everyone:"])
        let recs = ChatParser.parse(zoomExport([m, C]))
        XCTAssertEqual(recs.count, 2)
        XCTAssertEqual(recs[0].messageLines.count, 2)
    }

    func testNameContainingToStillFingerprintsWholeHeader() {
        let m = Msg("22:01:00", "Back to Basics", "hey")
        let r = ChatParser.parse(zoomExport([m]))[0]
        XCTAssertEqual(r.sender, "Back to Basics")
        XCTAssertEqual(r.recipient, "Everyone")
    }

    func testIdenticalMessagesGetDistinctOccurrences() {
        let lol = Msg("22:01:00", "Alice", "lol")
        let recs = ChatParser.parse(zoomExport([lol, lol, C]))
        XCTAssertEqual(recs.count, 3)
        XCTAssertEqual(recs[0].fingerprint, recs[1].fingerprint)
        XCTAssertNotEqual(recs[0].key, recs[1].key)
    }

    func testReactionLinesDoNotChangeIdentity() {
        let plain = ChatParser.parse(zoomExport([A]))[0]
        let reacted = ChatParser.parse(zoomExport([Msg("22:01:00", "Alice", "Hello everyone", extra: ["Bob, Carol:😂"])]))[0]
        XCTAssertEqual(reacted.reactionLines, ["Bob, Carol:😂"])
        XCTAssertEqual(plain.fingerprint, reacted.fingerprint)
        XCTAssertFalse(ChatParser.isReactionLine("note: remember this"))
        XCTAssertTrue(ChatParser.isReactionLine("Karen from finance:👍🏽"))
        XCTAssertTrue(ChatParser.isReactionLine("A, B:❤️"))
    }

    func testPreambleAndInvalidUTF8ArePreserved() {
        var data = Data("garbage preamble\n".utf8)
        data.append(contentsOf: [0xFF, 0xFE, 0x0A])
        data.append(zoomExport([A]))
        data.append(Data("22:09:00 From X to Everyone:\r\n\tno trailing newline".utf8))
        let recs = ChatParser.parse(data)
        XCTAssertEqual(recs.first?.kind, .unparsed)
        XCTAssertEqual(recs.count, 3)
        XCTAssertEqual(recs.reduce(Data()) { $0 + $1.raw }, data)
    }

    func testMeetingFolderParsing() {
        let i = MeetingFolderInfo.parse(folderName: "2026-09-28 22.18.01 $PrimeUpYourLife's Zoom Meeting")
        XCTAssertEqual(i.title, "$PrimeUpYourLife's Zoom Meeting")
        XCTAssertEqual(i.start, "2026-09-28 22:18:01")
        XCTAssertNil(MeetingFolderInfo.parse(folderName: "random").start)
    }
}

final class AnalysisTests: XCTestCase {
    func snap(_ seq: Int, _ msgs: [Msg]) -> SnapshotInput {
        let d = zoomExport(msgs)
        return SnapshotInput(seq: seq, sha256: Hash.sha256Hex(d), capturedAt: Timestamps.iso(Date()), records: ChatParser.parse(d))
    }

    func texts(_ a: MeetingAnalysis) -> [String] { a.master.map(\.record.messageText) }

    func testMasterNeverLosesContent() {
        let a = MeetingAnalysis(snapshots: [snap(1, [A, B, C]), snap(2, [A, C]), snap(3, [A, C, D])])
        XCTAssertEqual(texts(a), ["Hello everyone", "This will be deleted", "Hi all", "Late arrival"])
        XCTAssertEqual(a.events.count, 1)
        XCTAssertEqual(a.events[0].record.messageText, B.lines[0])
        XCTAssertEqual(a.events[0].kind, .missingFromLaterExport)
        XCTAssertEqual(a.events[0].lastSeenSeq, 1)
        XCTAssertEqual(a.events[0].firstMissingSeq, 2)
        XCTAssertNil(a.events[0].reappearedSeq)
        XCTAssertEqual(a.stats(for: 3)?.newRecords, 1)
    }

    func testRemovedDuplicateIsDetectedAndKept() {
        let lol = Msg("22:01:30", "Alice", "lol")
        let a = MeetingAnalysis(snapshots: [snap(1, [A, lol, lol, C]), snap(2, [A, lol, C])])
        XCTAssertEqual(a.master.filter { $0.record.messageText == "lol" }.count, 2)
        XCTAssertEqual(a.events.count, 1)
    }

    func testReappearanceHistory() {
        let a = MeetingAnalysis(snapshots: [snap(1, [A, B]), snap(2, [A, B]), snap(3, [A]), snap(4, [A]), snap(5, [A, B])])
        XCTAssertEqual(a.events.count, 1)
        XCTAssertEqual(a.events[0].reappearedSeq, 5)
        let key = a.events[0].recordKey
        let h = ReportWriter.historyLines(present: a.presence[key]!, from: 1, to: 5)
        XCTAssertTrue(h.contains("Observed:       Snapshots 001–002"))
        XCTAssertTrue(h.contains("Missing:        Snapshots 003–004"))
        XCTAssertTrue(h.contains("Observed again: Snapshot 005"))
    }

    func testEditIsClassifiedAsChanged() {
        let edited = Msg("22:02:00", "Bob", "This was edited")
        let a = MeetingAnalysis(snapshots: [snap(1, [A, B]), snap(2, [A, edited])])
        XCTAssertEqual(a.events.count, 1)
        XCTAssertEqual(a.events[0].kind, .changedInLaterExport)
        XCTAssertEqual(texts(a), ["Hello everyone", "This will be deleted", "This was edited"])
    }

    func testReactionChangeIsNotADeletionAndMasterKeepsRichestVariant() {
        let reacted = Msg("22:01:00", "Alice", "Hello everyone", extra: ["Bob, Carol:😂"])
        let a = MeetingAnalysis(snapshots: [snap(1, [A]), snap(2, [reacted]), snap(3, [A])])
        XCTAssertTrue(a.events.isEmpty)
        XCTAssertEqual(a.master.count, 1)
        XCTAssertEqual(a.master[0].record.reactionLines, ["Bob, Carol:😂"])
    }

    func testOrderedUnion() {
        XCTAssertEqual(MeetingAnalysis.orderedUnion(master: ["a", "b", "c"], snapshot: ["a", "c", "d"]), ["a", "b", "c", "d"])
        XCTAssertEqual(MeetingAnalysis.orderedUnion(master: ["a", "c"], snapshot: ["a", "b", "c"]), ["a", "b", "c"])
        XCTAssertEqual(MeetingAnalysis.orderedUnion(master: ["a", "b"], snapshot: ["b", "a"]), ["a", "b"])
        XCTAssertEqual(MeetingAnalysis.orderedUnion(master: [], snapshot: ["x"]), ["x"])
    }
}
