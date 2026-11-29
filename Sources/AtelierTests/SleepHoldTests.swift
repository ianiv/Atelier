@testable import Atelier
import Foundation
import Testing

/// Keeping the Mac awake while generating: the rule, the activity's begin/end bookkeeping, and
/// the setting's default.
@Suite(.tags(.smoke))
@MainActor
struct SleepHoldTests {
  @Test func holdsOnlyWhenOnAndRunning() {
    #expect(SleepHold.shouldHold(settingOn: true, anyRunning: true))
    #expect(!SleepHold.shouldHold(settingOn: true, anyRunning: false))
    #expect(!SleepHold.shouldHold(settingOn: false, anyRunning: true))
    #expect(!SleepHold.shouldHold(settingOn: false, anyRunning: false))
  }

  @Test func activityBeginsOnceAndEndsOnce() {
    var begun = 0
    var ended = 0
    let activity = SleepActivity(
      begin: { begun += 1; return NSObject() },
      end: { _ in ended += 1 })
    activity.update(hold: false)
    #expect(begun == 0 && ended == 0)
    activity.update(hold: true)
    activity.update(hold: true)
    #expect(begun == 1 && activity.isHolding)
    activity.update(hold: false)
    activity.update(hold: false)
    #expect(ended == 1 && !activity.isHolding)
  }

  @Test func deinitEndsAHeldActivity() {
    var ended = 0
    var activity: SleepActivity? = SleepActivity(begin: { NSObject() }, end: { _ in ended += 1 })
    activity?.update(hold: true)
    activity = nil
    #expect(ended == 1)
  }

  @Test func keepsAwakeDefaultsOn() {
    let saved = UserDefaults.standard.object(forKey: AppSettings.keepsAwakeKey)
    defer { UserDefaults.standard.set(saved, forKey: AppSettings.keepsAwakeKey) }
    UserDefaults.standard.removeObject(forKey: AppSettings.keepsAwakeKey)
    #expect(AppSettings.keepsAwake)
  }
}
