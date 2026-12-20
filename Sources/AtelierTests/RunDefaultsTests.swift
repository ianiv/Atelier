@testable import Atelier
import Combine
import Foundation
import SwiftUI
import Testing

/// Unit tests run as a scripted run does, so `RunDefaults.store` here is the one scripted runs get.
@Suite(.tags(.smoke))
@MainActor
struct RunDefaultsTests {
  private struct Shown: View {
    @AppStorage private var value: Int

    init(key: String) {
      _value = AppStorage(wrappedValue: 1, key, store: RunDefaults.store)
    }

    var body: some View {
      Text("\(value)")
    }
  }

  private func key() -> String {
    "runDefaultsTest." + UUID().uuidString
  }

  private func savedValue(_ key: String) -> Any? {
    Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }?[key]
  }

  @Test func storeIsNotTheSavedSettings() {
    #expect(Automation.isRequested)
    #expect(RunDefaults.store !== UserDefaults.standard)
  }

  @Test func writesGoToTheLaunchArgumentsAndReadBack() {
    let key = key()
    defer { RunDefaults.store.removeObject(forKey: key) }
    RunDefaults.set(5, forKey: key)
    #expect(RunDefaults.store.integer(forKey: key) == 5)
    #expect(UserDefaults.standard.integer(forKey: key) == 5)
    #expect(savedValue(key) == nil)
    RunDefaults.store.set(["a", "b"], forKey: key)
    #expect(RunDefaults.store.stringArray(forKey: key) == ["a", "b"])
    RunDefaults.store.set("YES", forKey: key)
    #expect(RunDefaults.store.bool(forKey: key))
    RunDefaults.store.set(2.5, forKey: key)
    #expect(RunDefaults.store.double(forKey: key) == 2.5)
    #expect(RunDefaults.store.string(forKey: key) == "2.5")
    #expect(savedValue(key) == nil)
  }

  @Test func aRemovedKeyReadsAsItsRegisteredDefault() {
    let key = key()
    UserDefaults.standard.register(defaults: [key: 9])
    RunDefaults.set(3, forKey: key)
    #expect(RunDefaults.store.integer(forKey: key) == 3)
    RunDefaults.store.removeObject(forKey: key)
    #expect(RunDefaults.store.integer(forKey: key) == 9)
    #expect(UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[key] == nil)
  }

  @Test func appStorageReadsAndWritesIt() {
    let key = key()
    defer { RunDefaults.store.removeObject(forKey: key) }
    let storage = AppStorage(wrappedValue: 1, key, store: RunDefaults.store)
    #expect(storage.wrappedValue == 1)
    RunDefaults.set(4, forKey: key)
    #expect(storage.wrappedValue == 4)
    storage.projectedValue.wrappedValue = 7
    #expect(RunDefaults.store.integer(forKey: key) == 7)
    #expect(savedValue(key) == nil)
  }

  /// A view showing an `@AppStorage` on the store draws again when the store changes.
  @Test func aViewRedrawsWhenItChanges() async {
    let key = key()
    defer { RunDefaults.store.removeObject(forKey: key) }
    let renderer = ImageRenderer(content: Shown(key: key))
    _ = renderer.cgImage
    var changes = 0
    let observation = renderer.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }
    RunDefaults.set(8, forKey: key)
    for _ in 0..<50 where changes == 0 {
      try? await Task.sleep(for: .milliseconds(20))
    }
    #expect(changes > 0)
  }

  /// Every `AppStorage` in the app's sources names the store (`RunDefaults.store`), so a scripted
  /// run never writes the saved settings through one: one without a `store:` writes them directly.
  @Test nonisolated func everyAppStorageUsesTheRunStore() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Atelier")
    let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
      .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    #expect(files.count > 100)
    var unscoped: [String] = []
    var found = 0
    for file in files {
      let text = try String(contentsOf: file, encoding: .utf8)
      for call in Self.appStorageCalls(in: text) {
        found += 1
        if !call.contains("store: RunDefaults.store") { unscoped.append("\(file.lastPathComponent): \(call)") }
      }
    }
    #expect(found > 50)
    #expect(unscoped.isEmpty, "AppStorage without store: RunDefaults.store:\n\(unscoped.joined(separator: "\n"))")
  }

  /// The argument lists of the `AppStorage(` calls and `@AppStorage(` attributes in `text`, from
  /// the name to the matching parenthesis.
  nonisolated static func appStorageCalls(in text: String) -> [String] {
    var calls: [String] = []
    var rest = text[...]
    while let start = rest.range(of: "AppStorage(") {
      var depth = 0
      var end = start.upperBound
      for index in rest[start.lowerBound...].indices {
        let character = rest[index]
        if character == "(" { depth += 1 }
        if character == ")" {
          depth -= 1
          if depth == 0 {
            end = rest.index(after: index)
            break
          }
        }
      }
      calls.append(String(rest[start.lowerBound..<end]))
      rest = rest[end...]
    }
    return calls
  }

  @Test nonisolated func findsAppStorageCalls() {
    let text = """
    @AppStorage("a") private var a = 1
    @AppStorage("b", store: RunDefaults.store) private var b = Self.make()
    _c = AppStorage(wrappedValue: Self.value(for: x), key(
      "c"), store: RunDefaults.store)
    """
    #expect(
      Self.appStorageCalls(in: text) == [
        #"AppStorage("a")"#, #"AppStorage("b", store: RunDefaults.store)"#,
        "AppStorage(wrappedValue: Self.value(for: x), key(\n  \"c\"), store: RunDefaults.store)",
      ])
  }
}
