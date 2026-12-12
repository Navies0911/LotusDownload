import XCTest
@testable import LotusDownload
import LotusDownloadEngine

final class LotusDownloadAppTests: XCTestCase {

    func testCustomURLSchemeParsing() {
        let url = URL(string: "lotusdownload://add?url=https%3A%2F%2Fexample.com%2Fvideo.mp4&referer=https%3A%2F%2Fexample.com&name=sample.mp4")!
        let parsed = SharedQueueBridge.parseCustomSchemeURL(url)
        XCTAssertNotNil(parsed)
        XCTAssertEqual(parsed?.urlString, "https://example.com/video.mp4")
        XCTAssertEqual(parsed?.referer, "https://example.com")
        XCTAssertEqual(parsed?.suggestedFileName, "sample.mp4")
    }

    func testLocalizationCoversChineseAndEnglish() {
        let en = AppStrings(language: .english)
        let zh = AppStrings(language: .zhHans)
        XCTAssertEqual(en.tabDownloads, "Downloads")
        XCTAssertEqual(zh.tabDownloads, "下载")
        XCTAssertEqual(en.tabBrowser, "Browser")
        XCTAssertEqual(zh.tabBrowser, "浏览器")
        XCTAssertEqual(en.tabFiles, "Files")
        XCTAssertEqual(zh.tabFiles, "文件")
        XCTAssertEqual(en.tabSettings, "Settings")
        XCTAssertEqual(zh.tabSettings, "设置")
    }
}
