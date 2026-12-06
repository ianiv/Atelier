import Foundation
@preconcurrency import NNC
import Synchronization

/// The tensors of a VAE file in the engine's format, by name and shape, split into the decoder's
/// and the encoder's: what decides whether one file can stand in for a model's own. `FirstStage`
/// builds the model's decoder (or encoder) for its version and reads the file's weights into it by
/// name, so a file fits when it has every tensor the model's own file has under the same names and
/// shapes. Element types and codecs don't matter: the engine reads FP32, BF16 and quantized
/// tensors alike.
nonisolated struct VAESignature: Hashable, Sendable {
  /// Tensor name to shape, for everything decoding reads: the decoder, and what goes with it
  /// (MiniMax H3's audio decoder and vocoder, LTX-2's).
  var decoder: [String: [Int]]
  /// Tensor name to shape for the encoders (`__encoder__`, `__video_encoder__`, …). Empty for a
  /// decoder-only file.
  var encoder: [String: [Int]]

  var hasEncoder: Bool { !encoder.isEmpty }

  /// How a file can stand in for a model's own VAE.
  enum Fit: Equatable, Sendable {
    /// Decodes and encodes: its encoder matches too.
    case full
    /// Decodes only; the model's own encoder keeps making the latents.
    case decoderOnly
  }

  /// How this file can replace the model's own VAE, whose signature is `reference`: nil unless it
  /// has the reference's decoder exactly, and either the same encoder or none.
  func fit(replacing reference: VAESignature) -> Fit? {
    guard !decoder.isEmpty, decoder == reference.decoder else { return nil }
    if encoder.isEmpty { return .decoderOnly }
    return encoder == reference.encoder ? .full : nil
  }

  /// Sorts tensor names into the two halves. The engine's VAE files name their parts
  /// `__decoder__[…]`, `__encoder__[…]`, `__video_encoder__[…]` and so on (the model names
  /// `FirstStage` gives its builders); everything whose part isn't an encoder is read when
  /// decoding.
  init(tensors: [(name: String, shape: [Int])]) {
    var decoder: [String: [Int]] = [:]
    var encoder: [String: [Int]] = [:]
    for (name, shape) in tensors {
      let part = name.split(separator: "[", maxSplits: 1).first.map(String.init) ?? name
      if part.contains("encoder") {
        encoder[name] = shape
      } else {
        decoder[name] = shape
      }
    }
    self.decoder = decoder
    self.encoder = encoder
  }

  /// Reads a file's tensor names and shapes (no weights). Nil when it isn't a store the engine
  /// could read or holds no tensors.
  ///
  /// Through s4nnc's own store, as the engine reads model files: a second SQLite library's
  /// connection to a file the engine has open would drop the engine's locks on it when it closed.
  /// Read-only; nothing is written beside the file.
  static func read(path: String) -> VAESignature? {
    guard FileManager.default.isReadableFile(atPath: path) else { return nil }
    let graph = DynamicGraph()
    var tensors: [(name: String, shape: [Int])] = []
    let opened = graph.openStore(path, flags: .readOnly) { store in
      for key in store.keys {
        guard let tensor = store.read(like: key) else { continue }
        tensors.append((key, Array(tensor.shape)))
      }
    }
    guard case .success = opened, !tensors.isEmpty else { return nil }
    return VAESignature(tensors: tensors)
  }

  /// Signatures already read, by path, with the file's size and modification date then, so a
  /// file is read again only when it changed.
  private static let cache = Mutex<[String: (size: Int64, modified: Date, signature: VAESignature?)]>([:])

  /// `read(path:)`, from the cache while the file's size and date are unchanged. Blocks on the
  /// file's reads: call it off the main actor.
  static func cached(path: String) -> VAESignature? {
    let attributes = try? FileManager.default.attributesOfItem(atPath: path)
    guard let size = (attributes?[.size] as? NSNumber)?.int64Value,
          let modified = attributes?[.modificationDate] as? Date
    else { return nil }
    if let hit = cache.withLock({ $0[path] }), hit.size == size, hit.modified == modified {
      return hit.signature
    }
    let signature = read(path: path)
    cache.withLock { $0[path] = (size, modified, signature) }
    return signature
  }
}
