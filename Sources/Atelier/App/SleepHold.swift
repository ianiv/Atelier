import Foundation

/// Whether Atelier holds the Mac awake. Pure so the rule is testable.
enum SleepHold {
  /// Hold while the setting is on and any job (here or on a paired server) is running. Waiting
  /// jobs don't count: a paused queue shouldn't keep the Mac awake.
  nonisolated static func shouldHold(settingOn: Bool, anyRunning: Bool) -> Bool {
    settingOn && anyRunning
  }
}

/// The process-info activity that stops idle system sleep while Atelier works. Only system sleep:
/// the display may still turn off, so this never uses `.idleDisplaySleepDisabled`.
@MainActor
final class SleepActivity {
  private let begin: () -> NSObjectProtocol
  private let end: (NSObjectProtocol) -> Void
  private var token: NSObjectProtocol?

  /// `begin` and `end` are injectable so tests can count calls without touching the system.
  init(
    begin: @escaping () -> NSObjectProtocol = {
      ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Atelier is generating")
    },
    end: @escaping (NSObjectProtocol) -> Void = { ProcessInfo.processInfo.endActivity($0) }
  ) {
    self.begin = begin
    self.end = end
  }

  var isHolding: Bool { token != nil }

  /// Idempotent: begins once when asked to hold, ends once when asked to release.
  func update(hold: Bool) {
    if hold, token == nil {
      token = begin()
    } else if !hold, let current = token {
      end(current)
      token = nil
    }
  }

  /// Isolated so it can read the main-actor state above (a plain deinit can't).
  isolated deinit {
    if let token { end(token) }
  }
}

/// The one app-wide holder: watches whether a job is running and the setting, and holds the
/// activity accordingly. Owned by `AtelierApp`, not a view, so closing every window mid-job (or
/// cancelling the quit alert) doesn't drop it. Observation re-arms after each change, and the
/// setting is followed through `UserDefaults.didChangeNotification` since it's a plain default.
@MainActor
final class SleepKeeper {
  private let activity: SleepActivity
  private let anyRunning: () -> Bool
  private let settingOn: () -> Bool
  private var observer: NSObjectProtocol?

  init(
    activity: SleepActivity = SleepActivity(),
    anyRunning: @escaping () -> Bool,
    settingOn: @escaping () -> Bool = { AppSettings.keepsAwake }
  ) {
    self.activity = activity
    self.anyRunning = anyRunning
    self.settingOn = settingOn
    observer = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated { self?.evaluate() }
    }
    track()
  }

  private func evaluate() {
    activity.update(hold: SleepHold.shouldHold(settingOn: settingOn(), anyRunning: anyRunning()))
  }

  /// Evaluates inside the tracking scope so whatever `anyRunning` reads is observed, then re-arms.
  private func track() {
    withObservationTracking {
      evaluate()
    } onChange: { [weak self] in
      Task { @MainActor in self?.track() }
    }
  }

  isolated deinit {
    if let observer { NotificationCenter.default.removeObserver(observer) }
  }
}
