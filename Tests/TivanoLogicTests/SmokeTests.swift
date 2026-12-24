import Foundation
import Testing

@Suite("Logic test target baseline")
struct LogicTestBaselineTests {
    @Test("Isolated temporary directory stays outside user Application Support")
    func isolatedTempDirectory() throws {
        let temp = try IsolatedTempDirectory(prefix: "baseline")
        let file = try temp.writeFile("nested/sample.txt", content: "hello")
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(!file.path.contains("/Library/Application Support/Tivano"))
        #expect(try String(contentsOf: file, encoding: .utf8) == "hello")
    }

    @Test("Core and Services compile together without App host")
    func coreAndServicesCompile() throws {
        let stats = SimpleDiff.unified(old: "a\nb\n", new: "a\nc\n")
        #expect(stats.additions == 1)
        #expect(stats.deletions == 1)
        let diff = try #require(stats.diff)
        #expect(diff.contains("-b"))
        #expect(diff.contains("+c"))
    }
}
