#if os(macOS)
@testable import Atelier
@preconcurrency import DataModels
import Testing

/// `--sampler`'s case-name table (`Automation.samplerCaseNames`) is written out by hand, because
/// `SamplerType` describes itself by title; this keeps it in step with the engine's cases.
@MainActor
struct AutomationSamplerTests {
  @Test func caseNamesCoverEverySampler() {
    let named = Automation.samplerCaseNames.map(\.1)
    #expect(Set(named) == Set(DataModels.SamplerType.allCases))
    #expect(named.count == DataModels.SamplerType.allCases.count)
    let names = Automation.samplerCaseNames.map { $0.0.lowercased() }
    #expect(Set(names).count == names.count)
    #expect(Automation.samplerNames["ddimtrailing"] == .dDIMTrailing)
    #expect(Automation.samplerNames["ddim trailing"] == .dDIMTrailing)
    #expect(Automation.samplerNames["dpmpp_2m_sde"] == .DPMPP2MSDE)
    #expect(Automation.samplerNames["er-sde"] == .ERSDE)
    #expect(Automation.samplerNames["heun"] == .heun)
  }

  /// `--self-refine`'s KJNodes-style plan for one range, 0-based and inclusive.
  @Test func selfRefineArgument() {
    #expect(Automation.parseSelfRefine("off") == .off)
    #expect(Automation.parseSelfRefine(" OFF ") == .off)
    #expect(Automation.parseSelfRefine("2-4:3") == .on(start: 2, end: 4, substeps: 3))
    #expect(Automation.parseSelfRefine("2-4") == .on(start: 2, end: 4, substeps: nil))
    #expect(Automation.parseSelfRefine("0-0:1") == .on(start: 0, end: 0, substeps: 1))
    #expect(Automation.parseSelfRefine("3") == .on(start: 3, end: 3, substeps: nil))
    #expect(Automation.parseSelfRefine("3:2") == .on(start: 3, end: 3, substeps: 2))
    for bad in ["", "on", "4-2", "-1-2", "2-4:0", "2-4:x", "2-4:3:1", "2-", "a-b", "1-2-3"] {
      #expect(Automation.parseSelfRefine(bad) == nil, "\(bad)")
    }
  }
}
#endif
