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
}
