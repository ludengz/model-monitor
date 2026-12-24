import Foundation
import JavaScriptCore

/// Where preferences and the record of shown alerts are kept. The keys and values
/// are the ones monitor/model.js reads from localStorage on Windows.
public protocol KeyValueStore: AnyObject {
    func string(forKey key: String) -> String?
    /// False when the value was not stored.
    func set(_ value: String, forKey key: String) -> Bool
}

/// Runs monitor/model.js and macos/menubar.js in JavaScriptCore. All usage logic
/// stays in those two files; Swift passes a snapshot in and reads a description out.
public final class UsageEngine {
    public enum Failure: Error, Equatable {
        case unavailable
        case script(String)
    }

    private let context: JSContext
    private let api: JSValue
    private let storage: JSValue
    private var exception: String?

    public init(modelSource: String, menuSource: String, store: KeyValueStore) throws {
        guard let context = JSContext() else { throw Failure.unavailable }
        self.context = context
        var loadError: String?
        context.exceptionHandler = { _, value in loadError = value?.toString() ?? "unknown error" }
        context.evaluateScript(modelSource, withSourceURL: URL(string: "model.js"))
        context.evaluateScript(menuSource, withSourceURL: URL(string: "menubar.js"))
        if let loadError { throw Failure.script(loadError) }
        guard let api = context.objectForKeyedSubscript("MenuBarModel"), api.isObject else {
            throw Failure.script("MenuBarModel is not defined")
        }
        self.api = api

        let read: @convention(block) (String) -> String? = { [weak store] key in store?.string(forKey: key) }
        let write: @convention(block) (String, String) -> Bool = { [weak store] key, value in store?.set(value, forKey: key) ?? false }
        guard let storage = api.invokeMethod("storageFrom", withArguments: [
            unsafeBitCast(read, to: AnyObject.self), unsafeBitCast(write, to: AnyObject.self),
        ]), storage.isObject else {
            throw Failure.script(loadError ?? "storage could not be created")
        }
        self.storage = storage
        context.exceptionHandler = { [weak self] _, value in self?.exception = value?.toString() ?? "unknown error" }
    }

    /// True for a bridge snapshot this build understands.
    public func accepts(_ text: String) -> Bool {
        call("accepts", [text])?.toBool() ?? false
    }

    public func view(snapshot: String?, connected: Bool, now: Date = Date()) -> MenuBarView? {
        guard let json = call("viewJson", [snapshot ?? NSNull(), connected, storage, Self.milliseconds(now)])?.toString() else { return nil }
        return (try? JSONDecoder().decode(MenuBarView.self, from: Data(json.utf8)))?.validated()
    }

    /// The notification due now, if any. It is recorded as shown before it is
    /// returned, so call this once per reading and show what it returns.
    public func dueAlert(snapshot: String?, connected: Bool, now: Date = Date()) -> UsageAlert? {
        guard let json = call("dueAlertJson", [snapshot ?? NSNull(), connected, storage, Self.milliseconds(now)])?.toString() else { return nil }
        return try? JSONDecoder().decode(UsageAlert?.self, from: Data(json.utf8))
    }

    /// The limit to fill up again on the Dynamic Island, if one has reset since the last
    /// call. It is recorded as shown before it is returned, so call this only while it
    /// can be shown: until then it waits, through sleep and restarts too.
    public func takeRefill(snapshot: String, now: Date = Date()) -> Refill? {
        guard let json = call("takeRefillJson", [snapshot, true, storage, Self.milliseconds(now)])?.toString() else { return nil }
        return (try? JSONDecoder().decode(Refill?.self, from: Data(json.utf8)))??.validated()
    }

    /// Pins a limit beside those already pinned, or unpins it. Pass the pins on
    /// screen (the view's `pinned`), so that one whose limit is no longer reported
    /// does not hold one of the three places; without them the stored pins count.
    public func togglePin(_ id: String, shown: [String]? = nil) { _ = call("togglePin", [storage, id, shown ?? NSNull()]) }
    /// Back to the limit the model chooses.
    public func unpinAll() { _ = call("unpinAll", [storage]) }
    public func setRemaining(_ remaining: Bool) { _ = call("setRemaining", [storage, remaining]) }
    public func setNotify(_ notify: Bool) { _ = call("setNotify", [storage, notify]) }
    public func setIsland(_ island: Bool) { _ = call("setIsland", [storage, island]) }
    public func setStyle(_ style: MenuBarView.Style) { _ = call("setStyle", [storage, style.rawValue]) }

    /// The last script error, for diagnostics; cleared by the next successful call.
    public private(set) var lastError: String?

    private func call(_ name: String, _ arguments: [Any]) -> JSValue? {
        exception = nil
        let result = api.invokeMethod(name, withArguments: arguments)
        if let exception {
            lastError = "\(name): \(exception)"
            return nil
        }
        lastError = nil
        return result
    }

    private static func milliseconds(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded()
    }
}

/// A store that lives only as long as the process: for tests and previews.
public final class MemoryStore: KeyValueStore {
    public private(set) var values: [String: String] = [:]
    public var writable = true

    public init() {}
    public func string(forKey key: String) -> String? { values[key] }
    public func set(_ value: String, forKey key: String) -> Bool {
        guard writable else { return false }
        values[key] = value
        return true
    }
}
