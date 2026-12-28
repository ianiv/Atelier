import CryptoKit
import Foundation
@preconcurrency import ModelOp
@preconcurrency import ModelZoo

/// The files MiniMax H3's video upscaler reads besides an H3 model's own: the community latent
/// upscaler (huggingface.co/LBH-123-AI/Minimax_h3_latent_Upscaler, Apache-2.0), converted to the
/// engine's format in a "MiniMax-H3-Upscaler" folder of the models folder, and MiniMax H3's VAE,
/// which H3 models share.
nonisolated enum H3UpscalerFiles {
  enum Failure: LocalizedError, Equatable {
    case missing, missingVAE, notOnThisDevice, notOnServers, wrongFile

    var errorDescription: String? {
      switch self {
      case .missing: "Download the H3 upscaler to use it."
      case .missingVAE: "The H3 upscaler needs MiniMax H3's VAE, which isn't in the models folder. Click Download H3 Upscaler."
      case .notOnThisDevice: "The H3 upscaler runs on Macs only."
      case .notOnServers: "H3 upscaling runs on this device. Choose it in Run on."
      case .wrongFile: "The file that arrived isn't the one published. Try again."
      }
    }
  }

  /// Whether this device runs it itself.
  static var runsHere: Bool {
    #if os(macOS)
      true
    #else
      false
    #endif
  }

  static let folderName = "MiniMax-H3-Upscaler"
  static let repository = "LBH-123-AI/Minimax_h3_latent_Upscaler"
  static let revision = "ac1ced10fad08fc720546129b2470cbc1d9979dc"
  /// The published 2D network in half precision, only there until it's converted.
  static let sourceName = "minimax_h3_latent_upscaler_2d_conv_v1_fp16.safetensors"
  static let sourceBytes: Int64 = 364_308_928
  static let sourceSHA256 = "6e0f35692784ba2376704a48a90fb07f90aef76ef21200d5525d6627a54fe909"
  static let source = URL(
    string: "https://huggingface.co/\(repository)/resolve/\(revision)/minimax_h3_latent_upscaler_2d_conv_v1/\(sourceName)")!
  /// The converted network.
  static let convertedName = "minimax_h3_latent_upscaler_2d_conv_v1_f16.ckpt"
  /// The least a whole converted file weighs: its tensors alone.
  static let convertedBytes: Int64 = 364_000_000

  /// MiniMax H3's VAE, which every H3 video model in the catalog names.
  static let vaeName = "minimax_h3_vae_f16.ckpt"
  static let vaeBytes: Int64 = 5_511_926_272
  static let vaeSHA256 = "d77c20bb0e092eb25e11d7b711f87293217350f129fa49010e9ee309f83ad14d"

  static var folder: URL {
    folderForChecks ?? URL(fileURLWithPath: AppSettings.modelsDirectory).appending(path: folderName)
  }

  /// Replaces `folder` for scripted checks, which never write to the models folder.
  nonisolated(unsafe) static var folderForChecks: URL?

  static var upscaler: URL { folder.appending(path: convertedName) }

  static func hasUpscaler(in folder: URL) -> Bool {
    (size(of: folder.appending(path: convertedName)) ?? 0) >= convertedBytes
  }

  static func size(of url: URL) -> Int64? {
    ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value
  }

  /// What's still needed before anything can be upscaled; nil when it's all here.
  static func missing(in folder: URL = folder, hasVAE: () -> Bool = { ModelZoo.isModelDownloaded(vaeName) }) -> Failure? {
    guard runsHere else { return .notOnThisDevice }
    if !hasUpscaler(in: folder) { return .missing }
    return hasVAE() ? nil : .missingVAE
  }

  /// Bytes Download would fetch.
  static func remainingBytes(in folder: URL = folder, hasVAE: Bool) -> Int64 {
    (hasUpscaler(in: folder) || size(of: folder.appending(path: sourceName)) == sourceBytes ? 0 : sourceBytes)
      + (hasVAE ? 0 : vaeBytes)
  }

  /// What's missing, and what Download would fetch, off the main actor: a models folder can be on a
  /// disk that takes seconds to wake.
  @concurrent static func look() async -> (missing: Failure?, remaining: Int64) {
    let folder = folder
    let hasVAE = ModelZoo.isModelDownloaded(vaeName)
    return (missing(in: folder, hasVAE: { hasVAE }), remainingBytes(in: folder, hasVAE: hasVAE))
  }

  /// Puts the converted upscaler in `folder`: `fetch` downloads the published file there unless a
  /// whole one is there already, its hash is checked, `convert` writes the engine's file, and the
  /// published one goes. A file that isn't the published one is removed, so trying again starts
  /// over; an interrupted download is `fetch`'s to resume. Does nothing when it's already there.
  @concurrent static func install(
    in folder: URL, fetch: @Sendable (_ url: URL, _ destination: URL) async throws -> Void,
    convert: @Sendable (_ source: String, _ destination: String) throws -> Void = {
      try MiniMaxH3LatentsUpscalerImporter.convert(filePath: $0, to: $1)
    },
    expected: (bytes: Int64, sha256: String) = (sourceBytes, sourceSHA256),
    isInstalled: @Sendable (URL) -> Bool = hasUpscaler(in:)
  ) async throws {
    guard !isInstalled(folder) else { return }
    let fileManager = FileManager.default
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    let published = folder.appending(path: sourceName)
    let converted = folder.appending(path: convertedName)
    if try !isPublished(published, expected) {
      try? fileManager.removeItem(at: published)
      try await fetch(source, published)
      guard try isPublished(published, expected) else {
        try? fileManager.removeItem(at: published)
        throw Failure.wrongFile
      }
    }
    try Task.checkCancellation()
    // Too small to be whole, or `isInstalled` would have found it; the importer won't replace it.
    try? fileManager.removeItem(at: converted)
    try convert(published.path, converted.path)
    try? fileManager.removeItem(at: published)
  }

  private static func isPublished(_ url: URL, _ expected: (bytes: Int64, sha256: String)) throws -> Bool {
    guard size(of: url) == expected.bytes else { return false }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hash = SHA256()
    while try autoreleasepool(invoking: {
      guard let data = try handle.read(upToCount: 1 << 22), !data.isEmpty else { return false }
      hash.update(data: data)
      return true
    }) {}
    return hash.finalize().hexString == expected.sha256
  }
}
