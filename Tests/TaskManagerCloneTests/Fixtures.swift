import Foundation

/// Load a captured fixture from Fixtures/ next to this source file.
///
/// Fixtures resolve relative to `#filePath` (the checked-out repo location),
/// NOT the bundle at runtime — unit tests run inside "TaskDeck.app" via
/// TEST_HOST, whose bundle has no fixture resources. `#filePath` is baked in
/// at compile time, so this works under any DerivedData location.
enum Fixtures {
    static var directory: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()          // TaskManagerCloneTests/
            .appendingPathComponent("Fixtures", isDirectory: true)
    }

    static func url(_ name: String) -> URL { directory.appendingPathComponent(name) }

    /// Raw text of a fixture. Throws (fails the test loudly) when missing —
    /// an absent fixture means capture-fixtures.sh was never run, never that
    /// the parser is wrong.
    static func load(_ name: String) throws -> String {
        try String(contentsOf: url(name), encoding: .utf8)
    }
}

/// Shorthand used by the fixture-driven suites.
func loadFixture(_ name: String) throws -> String { try Fixtures.load(name) }
