import Foundation

/// Defaults for tests that live only in memory.
///
/// A real suite writes a file into the user's own ~/Library/Preferences.
/// Emptying the suite afterwards leaves the file behind, and deleting the
/// file does not help: the system writes it again once the tests exit. So a
/// test hands the code under test one of these instead of a suite.
final class InMemoryDefaults: UserDefaults {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() {
        // The name is never written to: every read and write is overridden.
        super.init(suiteName: "InMemoryDefaults.unused")!
    }

    override func object(forKey defaultName: String) -> Any? {
        lock.lock()
        defer { lock.unlock() }
        return values[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        // Observers such as @AppStorage learn of changes through these.
        willChangeValue(forKey: defaultName)
        lock.lock()
        values[defaultName] = value
        lock.unlock()
        didChangeValue(forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        set(nil, forKey: defaultName)
    }

    override func removePersistentDomain(forName domainName: String) {
        lock.lock()
        values.removeAll()
        lock.unlock()
    }

    override func dictionaryRepresentation() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
