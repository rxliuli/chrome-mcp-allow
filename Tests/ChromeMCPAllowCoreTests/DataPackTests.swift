import XCTest
@testable import ChromeMCPAllowCore

final class DataPackTests: XCTestCase {
    func testParsesResourcesAndAliases() throws {
        let data = buildDataPack(
            SyntheticDataPackSpec(
                resources: [
                    10: "Allow remote debugging?",
                    11: "Allow",
                    12: "Cancel",
                    20: "Annuler",
                ],
                aliases: [30: 20]))
        let pack = try DataPack(data: data)
        XCTAssertEqual(pack.version, 5)
        XCTAssertEqual(pack.encoding, 1)
        XCTAssertEqual(pack.resourceCount, 4)
        XCTAssertEqual(pack.aliasCount, 1)
        XCTAssertEqual(pack.string(for: 10), "Allow remote debugging?")
        XCTAssertEqual(pack.string(for: 11), "Allow")
        XCTAssertEqual(pack.string(for: 12), "Cancel")
        XCTAssertEqual(pack.string(for: 20), "Annuler")
        // Alias 30 points at the resource entry whose id is 20.
        XCTAssertEqual(pack.string(for: 30), "Annuler")
        XCTAssertNil(pack.string(for: 999))
    }

    func testResolvesAliasByEntryIndexNotResourceID() throws {
        // Resource entries sorted by id: [5, 9, 40]; alias id 7 -> entry index 2 -> id 40.
        let data = buildDataPack(
            SyntheticDataPackSpec(
                resources: [5: "five", 9: "nine", 40: "forty"],
                aliases: [7: 40]))
        let pack = try DataPack(data: data)
        XCTAssertEqual(pack.resourceIDs, [5, 9, 40])
        XCTAssertEqual(pack.string(for: 7), "forty")
    }

    func testStripsBOMAndTrailingNULs() throws {
        let data = buildDataPack(
            SyntheticDataPackSpec(
                resources: [1: "Cancel", 2: "Annuler"],
                aliases: [3: 2],
                prependBOM: true,
                appendNUL: true))
        let pack = try DataPack(data: data)
        XCTAssertEqual(pack.string(for: 1), "Cancel")
        XCTAssertEqual(pack.string(for: 2), "Annuler")
        XCTAssertEqual(pack.string(for: 3), "Annuler")
    }

    func testRejectsBadHeaders() {
        XCTAssertThrowsError(try DataPack(data: Data())) { error in
            XCTAssertEqual(error as? DataPack.DataPackError, .tooSmall)
        }
        var v4 = buildDataPack(SyntheticDataPackSpec(resources: [1: "x"]))
        v4[0] = 4
        XCTAssertThrowsError(try DataPack(data: v4)) { error in
            XCTAssertEqual(error as? DataPack.DataPackError, .unsupportedVersion(4))
        }
        // Claim more resources than fit in the file.
        var truncated = buildDataPack(SyntheticDataPackSpec(resources: [1: "x"]))
        truncated[8] = 0xFF
        truncated[9] = 0x7F
        XCTAssertThrowsError(try DataPack(data: truncated)) { error in
            XCTAssertEqual(error as? DataPack.DataPackError, .truncated)
        }
    }
}
