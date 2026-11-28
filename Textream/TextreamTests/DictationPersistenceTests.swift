import XCTest
@testable import Textream

@MainActor
final class DictationPersistenceTests: XCTestCase {
    func testFinalWordsReturnToOriginalScriptAfterNavigation() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: directory.appendingPathComponent("scripts.json")),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport())
        )
        let original = store.createScript(title: "Dictation", pages: ["First", "Other page"])
        let selected = store.createScript(title: "Different script", pages: ["Untouched"])
        XCTAssertTrue(store.updateDictatedPage(scriptID: original.id, page: 0, replacing: ["First", "Other page"], with: "First words."))
        XCTAssertEqual(store.selectedScriptID, selected.id)
        XCTAssertEqual(store.activeScript?.pages, ["Untouched"])
        XCTAssertEqual(store.scripts.first { $0.id == original.id }?.pages, ["First words.", "Other page"])
        XCTAssertFalse(store.updateDictatedPage(scriptID: original.id, page: 0, replacing: ["First", "Other page"], with: "Stale overwrite"))
        XCTAssertFalse(store.updateDictatedPage(scriptID: original.id, page: 8, replacing: [], with: "Invalid page"))
        store.deleteScript(id: original.id)
        XCTAssertFalse(store.updateDictatedPage(scriptID: original.id, page: 0, replacing: ["First words.", "Other page"], with: "Resurrected"))
    }
}
