import XCTest
@testable import LotusDownloadEngine

final class HTTPHeaderParserTests: XCTestCase {

    func testParseStandardAnd64BitContentRange() {
        let small = HTTPHeaderParser.parseContentRange("bytes 0-1023/4096")
        XCTAssertEqual(small, ContentRangeInfo(start: 0, end: 1023, totalLength: 4096))
        XCTAssertEqual(small?.expectedChunkLength, 1024)

        // > 100 GB 64-bit byte offsets
        let hugeStart: Int64 = 110_000_000_000
        let hugeEnd: Int64 = 119_999_999_999
        let hugeTotal: Int64 = 120_000_000_000
        let huge = HTTPHeaderParser.parseContentRange("bytes \(hugeStart)-\(hugeEnd)/\(hugeTotal)")
        XCTAssertEqual(huge, ContentRangeInfo(start: hugeStart, end: hugeEnd, totalLength: hugeTotal))
        XCTAssertEqual(huge?.expectedChunkLength, 10_000_000_000)

        let empty416 = HTTPHeaderParser.parseContentRange("bytes */0")
        XCTAssertEqual(empty416, ContentRangeInfo(start: nil, end: nil, totalLength: 0))

        let unknownTotal = HTTPHeaderParser.parseContentRange("bytes 0-511/*")
        XCTAssertEqual(unknownTotal, ContentRangeInfo(start: 0, end: 511, totalLength: nil))

        // Invalid ranges must return nil
        XCTAssertNil(HTTPHeaderParser.parseContentRange("bytes 500-100/1000"))
        XCTAssertNil(HTTPHeaderParser.parseContentRange("bytes 0-1000/1000"))
        XCTAssertNil(HTTPHeaderParser.parseContentRange("items 0-10/20"))
    }

    func testParseContentDispositionAndSanitize() {
        let utf8Header = "attachment; filename=\"fallback.bin\"; filename*=UTF-8''%E8%8E%B2%E8%8A%B1%E4%B8%8B%E8%BD%BD.zip"
        XCTAssertEqual(HTTPHeaderParser.parseContentDispositionFilename(utf8Header), "莲花下载.zip")

        let basic = "attachment; filename=\"ubuntu-24.04.iso\""
        XCTAssertEqual(HTTPHeaderParser.parseContentDispositionFilename(basic), "ubuntu-24.04.iso")

        // Path traversal sanitization
        let malicious = "attachment; filename=\"../../etc/passwd\""
        XCTAssertEqual(HTTPHeaderParser.parseContentDispositionFilename(malicious), "passwd")
    }

    func testParseRetryAfterSecondsAndHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(HTTPHeaderParser.parseRetryAfter("12", now: now), 12)
        XCTAssertEqual(HTTPHeaderParser.parseRetryAfter("0", now: now), 0)

        // Exact IMF-fixdate 60 seconds after `now`
        let futureDate = now.addingTimeInterval(60)
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let header = fmt.string(from: futureDate)
        let parsed = HTTPHeaderParser.parseRetryAfter(header, now: now)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed!, 60.0, accuracy: 1.0)
    }

    func testValidatorConsistencyAndIfRange() {
        XCTAssertTrue(HTTPHeaderParser.isStrongETag("\"abc-123\""))
        XCTAssertFalse(HTTPHeaderParser.isStrongETag("W/\"abc-123\""))

        XCTAssertEqual(
            HTTPHeaderParser.ifRangeValidator(etag: "\"strong\"", lastModified: "Wed, 01 Jan 2025 00:00:00 GMT"),
            "\"strong\""
        )
        XCTAssertEqual(
            HTTPHeaderParser.ifRangeValidator(etag: "W/\"weak\"", lastModified: "Wed, 01 Jan 2025 00:00:00 GMT"),
            "Wed, 01 Jan 2025 00:00:00 GMT"
        )

        XCTAssertNil(HTTPHeaderParser.validateConsistency(
            expectedETag: "\"v1\"",
            expectedLastModified: "Wed, 01 Jan 2025 00:00:00 GMT",
            expectedTotalBytes: 1024,
            actualETag: "\"v1\"",
            actualLastModified: "Wed, 01 Jan 2025 00:00:00 GMT",
            actualTotalBytes: 1024
        ))

        XCTAssertNotNil(HTTPHeaderParser.validateConsistency(
            expectedETag: "\"v1\"",
            expectedLastModified: nil,
            expectedTotalBytes: 1024,
            actualETag: "\"v2\"",
            actualLastModified: nil,
            actualTotalBytes: 1024
        ))

        XCTAssertNotNil(HTTPHeaderParser.validateConsistency(
            expectedETag: "\"v1\"",
            expectedLastModified: nil,
            expectedTotalBytes: 1024,
            actualETag: "\"v1\"",
            actualLastModified: nil,
            actualTotalBytes: 2048
        ))
    }
}
