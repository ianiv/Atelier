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
  private nonisolated(unsafe) let begin: () -> NSObjectProtocol
  private nonisolated(unsafe) let end: (NSObjectProtocol) -> Void
  private nonisolated(unsafe) var token: NSObjectProtocol?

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

  /// `nonisolated(unsafe)` state: a deinit isn't main-actor isolated, and by then nothing else can
  /// reach the instance.
  deinit {
    if let token { end(token) }
  }
}
