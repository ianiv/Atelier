@preconcurrency import _MediaGenerationKit
import Accelerate
import CoreGraphics
import CryptoKit
@preconcurrency import DataModels
@preconcurrency import Dflat
@preconcurrency import Diffusion
import Foundation
import ImageIO
@preconcurrency import NNC
import ProjectFormat
@preconcurrency import SQLiteDflat
import Synchronization
import UniformTypeIdentifiers

/// A canvas layer (`tensordata`); the bare name clashes with another module's `TensorData`.
private typealias Layer = ProjectFormat.TensorData

/// A step in a project's history, keyed like Draw Things: the branch and the step number.
nonisolated struct StepID: Hashable, Codable, Sendable {
  var lineage: Int64
  var logicalTime: Int64
}

/// A project's overrides of the output folder settings; nil follows Settings.
nonisolated struct ProjectOutput: Equatable, Sendable {
  var saves: Bool?
  var folder: String?

  var effectiveSaves: Bool { saves ?? AppSettings.savesToOutputFolder }
  var effectiveFolder: String { folder ?? AppSettings.outputFolder }
}

/// One project file in Draw Things' format: a SQLite database holding dflat tables (history
/// steps, canvas layers, thumbnails) and an s4nnc tensor store (the full-resolution images).
/// Writes follow `ImageHistoryManager.pushHistory`/`addImage` in the engine's History library.
///
/// A step can follow any earlier one, which branches the history as Draw Things does (see
/// `append`); `ProjectTree` reads the branches back.
final nonisolated class Project: Sendable {
  let url: URL
  private let workspace: SQLiteWorkspace
  /// Only used to open the tensor store; no computation runs on it.
  private let graph = DynamicGraph()
  /// One opening of the tensor store at a time.
  private let storeAccess = Mutex(())
  private let isClosed = Mutex(false)

  var name: String { url.deletingPathExtension().lastPathComponent }

  init(url: URL) {
    self.url = url
    #if os(iOS)
      // Readable while the iPad is locked, once it's been unlocked since starting, as the queue
      // needs when it runs in the background. Applies to files as they're created.
      let protection = SQLiteWorkspace.FileProtectionLevel.completeFileProtectionUntilFirstUserAuthentication
    #else
      let protection = SQLiteWorkspace.FileProtectionLevel.noProtection
    #endif
    // Serial writes. dflat's default `.concurrent` mode runs a transaction over several tables on
    // the first table's queue, which then blocks a dispatch worker in `group.wait()` until each
    // other table's queue runs a block that suspends it (`SQLiteWorkspace.performChanges`,
    // `ConcurrentSQLiteTableSpace.enterAndSuspend`). Nearly every write here spans several tables,
    // so enough projects writing at once (parallel tests: ~90) used up the worker threads those
    // blocks need and deadlocked. The suspends are also queued one table at a time, so two
    // overlapping writes to one project can each suspend a queue the other waits on. `.serial`
    // runs each project's transactions one after another on one queue and never waits.
    // A new file starts in incremental mode, so its free pages can be given back without a full
    // VACUUM (`ProjectCompaction`). A file that's there already gets its -wal and -shm first, if
    // it came without them, or every read would find it empty.
    ProjectCompaction.makeReadable(at: url)
    ProjectCompaction.createDatabase(at: url)
    workspace = SQLiteWorkspace(filePath: url.path, fileProtectionLevel: protection, writeConcurrency: .serial)
    ProjectCompaction.didOpen(url)
  }

  deinit {
    guard !isClosed.withLock({ $0 }) else { return }
    // Shutting down drains the connection pool synchronously, waiting on its default-QoS
    // threads. The last release is often on the main thread (switching projects), so shut down
    // from a background queue instead of blocking the UI behind lower-priority work.
    // Its -wal is then checkpointed into the file, staying in WAL mode (no `.truncate`, which
    // would switch it to DELETE), so the .sqlite3 alone is the whole project for anyone copying it,
    // unless another `Project` still has it open. Then the pages its deletes freed go back to the
    // disk, unless it's opened again meanwhile.
    let workspace = workspace
    let url = url
    DispatchQueue.global(qos: .utility).async {
      workspace.shutdown(flags: [], completion: nil)
      ProjectCompaction.didClose(url)
      if !ProjectCompaction.isOpen(url) { ProjectCompaction.checkpoint(at: url, timeout: 5) }
      ProjectCompaction.scheduleCleanUp(at: url, whileOpen: false)
    }
  }

  /// False once `close` has run (a rename does, before moving the file).
  var isOpen: Bool { !isClosed.withLock { $0 } }

  /// Finishes pending writes and closes the database. The project can't be used afterwards. No
  /// clean-up follows (`ProjectCompaction`), unlike when a project is let go: what closes one
  /// (a rename, a delete, Compact Project…) does something to the file straight after.
  @concurrent func close() async {
    let wasClosed = isClosed.withLock {
      let wasClosed = $0
      $0 = true
      return wasClosed
    }
    guard !wasClosed else { return }
    // A tensor write already past its check (`withWritableStore`) finishes before the files can
    // move; any later one finds the project closed.
    storeAccess.withLock { _ in }
    await withCheckedContinuation { continuation in
      workspace.shutdown(flags: [.truncate]) { continuation.resume() }
    }
    ProjectCompaction.didClose(url)
  }

  /// Whether Compact Project… was turned down for this project, kept in the project file so it
  /// follows a rename. Draw Things ignores the key.
  var declinedCompaction: Bool {
    get { workspace.dictionary["atelier_compact_declined", Bool.self] ?? false }
    set { workspace.dictionary["atelier_compact_declined", Bool.self] = newValue ? true : nil }
  }

  // MARK: - Reading

  /// Runs `body` on this project off the main actor: reads decode images and open the database.
  @concurrent func read<T: Sendable>(_ body: @Sendable (Project) -> T) async -> T {
    body(self)
  }

  /// Every generated step on every branch, newest first.
  func items() -> [HistoryItem] {
    tree().itemsNewestFirst
  }

  /// The steps and how they connect; `items` false leaves out History's items.
  func tree(items: Bool = true) -> ProjectTree {
    workspace.fetchWithinASnapshot { readTree(items: items) }
  }

  /// `tree` for a caller already in a snapshot: `fetchWithinASnapshot` doesn't nest (the inner one
  /// ends the outer).
  private func readTree(items: Bool) -> ProjectTree {
    ProjectTree(
      nodes: Array(workspace.fetch(for: TensorHistoryNode.self).all()),
      layers: Array(workspace.fetch(for: Layer.self).all()),
      clips: items ? Array(workspace.fetch(for: Clip.self).all()) : [],
      moods: items ? Array(workspace.fetch(for: TensorMoodboardData.self).all()) : [], items: items)
  }

  /// The step with the greatest key, `ProjectTree.newest`, which every new step becomes (it extends
  /// the newest or forks into a greater lineage), read as one row.
  func newestStep() -> StepID? {
    workspace.fetch(for: TensorHistoryNode.self)
      .all(limit: .limit(1), orderBy: [TensorHistoryNode.lineage.descending, TensorHistoryNode.logicalTime.descending])
      .first.map { StepID(lineage: $0.lineage, logicalTime: $0.logicalTime) }
  }

  /// The item for the step the agent job `id` saved (`Profile.agentJobId`), the newest when more
  /// than one records it; nil when none does. Only a step whose profile holds the id's bytes is
  /// decoded, and the tree is built only once one matches, so a miss in a large project is cheap.
  func item(agentJobID id: String) -> HistoryItem? {
    guard !id.isEmpty else { return nil }
    let matches = workspace.fetch(for: TensorHistoryNode.self).all().filter { node in
      Self.contains(node.profileData, id) && ProjectMapping.Profile(node.profileData)?.agentJobId == id
    }
    guard !matches.isEmpty else { return nil }
    let tree = tree()
    return matches.sorted { $0.wallClock > $1.wallClock }.lazy
      .compactMap { tree.items[StepID(lineage: $0.lineage, logicalTime: $0.logicalTime)] }.first
  }

  /// The input of an Edit step: its parent, when the parent is still the recorded input
  /// (`tensorId`: its image, or an input entry's key). Nil once that step was deleted (the step now
  /// before it is another). With the image's tensor, which for an entry is the canvas's.
  func input(of id: StepID, tensorId: Int64) -> (id: StepID, image: CGImage, imageTensorId: Int64)? {
    let tree = tree(items: false)
    guard let parent = tree.steps[id]?.parent, tree.steps[parent]?.key == tensorId,
          let imageTensorId = tree.steps[parent]?.tensorId, let image = image(tensorId: imageTensorId)
    else { return nil }
    return (parent, image, imageTensorId)
  }

  /// The current step as Draw Things records it (`image_seek_to`, plus `image_seek_to_lineage`
  /// when it isn't the greatest lineage at that step number), if it names a step.
  func storedCurrentStep(in tree: ProjectTree) -> StepID? {
    guard let time = workspace.dictionary["image_seek_to", Int.self] else { return nil }
    if let lineage = workspace.dictionary["image_seek_to_lineage", Int.self] {
      let id = StepID(lineage: Int64(lineage), logicalTime: Int64(time))
      if tree.steps[id] != nil { return id }
    }
    return tree.sacredStep(at: Int64(time))
  }

  /// Records the current step for the next open (and for Draw Things); nil means the newest.
  func setCurrentStep(_ id: StepID?) {
    workspace.dictionary["image_seek_to", Int.self] = id.map { Int($0.logicalTime) }
    workspace.dictionary["image_seek_to_lineage", Int.self] = id.map { Int($0.lineage) }
  }

  /// The project's own output folder settings, kept in the project file so they follow a rename.
  var output: ProjectOutput {
    get {
      ProjectOutput(
        saves: workspace.dictionary["atelier_output_save", Bool.self],
        folder: workspace.dictionary["atelier_output_folder", String.self])
    }
    set {
      workspace.dictionary["atelier_output_save", Bool.self] = newValue.saves
      workspace.dictionary["atelier_output_folder", String.self] =
        newValue.folder.flatMap { $0.isEmpty ? nil : $0 }
    }
  }

  /// The project's timelines as JSON (`TimelineStore`), kept in the project file so they follow
  /// a rename or a copy. Draw Things ignores the key.
  var timelinesJSON: String? {
    get { workspace.dictionary["atelier_timelines", String.self] }
    set { workspace.dictionary["atelier_timelines", String.self] = newValue }
  }

  /// Star ratings (1 to 5) by image tensor, which a fork or delete doesn't renumber; unrated
  /// images aren't listed. Kept as JSON in the project file, which Draw Things ignores.
  var ratings: [Int64: Int] {
    get {
      guard let json = workspace.dictionary["atelier_ratings", String.self],
            let stored = try? JSONDecoder().decode([String: Int].self, from: Data(json.utf8))
      else { return [:] }
      return Dictionary(
        stored.compactMap { key, value in Int64(key).map { ($0, value) } },
        uniquingKeysWith: { a, _ in a })
    }
    set {
      let stored = Dictionary(newValue.map { (String($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
      workspace.dictionary["atelier_ratings", String.self] = stored.isEmpty
        ? nil : (try? JSONEncoder().encode(stored)).map { String(decoding: $0, as: UTF8.self) }
    }
  }

  /// Waits until the dictionary's writes (ratings and the rest, which the setters save in the
  /// background) are in the file. It blocks its thread, so call it only inside `read`.
  func flushDictionary() {
    workspace.dictionary.synchronize()
  }

  /// The mask an image last had on the canvas (`HistoryStore.setMask`), under
  /// `atelier_mask_<image tensor id>` as `CanvasMask` JSON, the way ratings and timelines are kept:
  /// by tensor, which a fork or delete doesn't renumber, in the project file, which Draw Things
  /// ignores. An empty mask records one cleared on an image that has an older mask to fall back to
  /// (`HistoryStore.storedMask`); nil is no key.
  func storedMask(forImage tensorId: Int64) -> CanvasMask? {
    workspace.dictionary[Self.maskKey(tensorId), String.self]
      .flatMap { try? JSONDecoder().decode(CanvasMask.self, from: Data($0.utf8)) }
  }

  /// Keeps `mask` as the image's (`storedMask`); nil removes the key.
  func setStoredMask(_ mask: CanvasMask?, forImage tensorId: Int64) {
    workspace.dictionary[Self.maskKey(tensorId), String.self] =
      mask.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
  }

  /// The images with a kept mask, true when it paints anything (false for a cleared one). Reads
  /// every key (slow for a dictionary), so it's read once per opening (`HistoryStore.reload`).
  func storedMaskImages() -> [Int64: Bool] {
    let cleared = (try? JSONEncoder().encode(CanvasMask())).map { String(decoding: $0, as: UTF8.self) }
    var images: [Int64: Bool] = [:]
    for key in workspace.dictionary.keys where key.hasPrefix(Self.maskKeyPrefix) {
      guard let tensorId = Int64(key.dropFirst(Self.maskKeyPrefix.count)),
            let json = workspace.dictionary[key, String.self]
      else { continue }
      images[tensorId] = json != cleared
    }
    return images
  }

  /// Removes the kept masks of images no step shows any more (deleted), unless another step still
  /// has that image. Returns the images whose mask went.
  @discardableResult
  func pruneStoredMasks(keeping tree: ProjectTree) -> [Int64] {
    let gone = storedMaskImages().keys.filter { tree.step(tensorId: $0) == nil }
    for tensorId in gone { setStoredMask(nil, forImage: tensorId) }
    return Array(gone)
  }

  /// The `shuffle_<id>` tensor of each moodboard image (`MoodboardItem.ID`) an input entry stored,
  /// as `atelier_moodboard_shuffles` JSON, so the next entry shares it (`HistoryStore.saveEntry`).
  var moodboardShuffles: [UUID: Int64] {
    get {
      guard let json = workspace.dictionary["atelier_moodboard_shuffles", String.self],
            let stored = try? JSONDecoder().decode([String: Int64].self, from: Data(json.utf8))
      else { return [:] }
      return Dictionary(
        stored.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { a, _ in a })
    }
    set {
      let stored = Dictionary(newValue.map { ($0.key.uuidString, $0.value) }, uniquingKeysWith: { a, _ in a })
      workspace.dictionary["atelier_moodboard_shuffles", String.self] = stored.isEmpty
        ? nil : (try? JSONEncoder().encode(stored)).map { String(decoding: $0, as: UTF8.self) }
    }
  }

  private static let maskKeyPrefix = "atelier_mask_"
  private static func maskKey(_ tensorId: Int64) -> String { maskKeyPrefix + String(tensorId) }

  /// The paint layer an image last had on the canvas (`HistoryStore.setPaint`), under
  /// `atelier_paint_<image tensor id>` as `CanvasPaint` JSON, kept as its mask is (`storedMask`):
  /// by tensor, in the project file, which Draw Things ignores. Nil is no key; a cleared layer
  /// removes it, as there's nothing older to fall back to.
  func storedPaint(forImage tensorId: Int64) -> CanvasPaint? {
    workspace.dictionary[Self.paintKey(tensorId), String.self]
      .flatMap { try? JSONDecoder().decode(CanvasPaint.self, from: Data($0.utf8)) }
  }

  /// Keeps `paint` as the image's (`storedPaint`); nil removes the key.
  func setStoredPaint(_ paint: CanvasPaint?, forImage tensorId: Int64) {
    workspace.dictionary[Self.paintKey(tensorId), String.self] =
      paint.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
  }

  /// The images with a kept paint layer. Reads every key (slow for a dictionary): for pruning.
  func storedPaintImages() -> [Int64] {
    workspace.dictionary.keys.filter { $0.hasPrefix(Self.paintKeyPrefix) }.compactMap { Int64($0.dropFirst(Self.paintKeyPrefix.count)) }
  }

  /// Removes the kept paint of images no step shows any more (deleted), as `pruneStoredMasks`
  /// does for masks. Returns the images whose paint went.
  @discardableResult
  func pruneStoredPaint(keeping tree: ProjectTree) -> [Int64] {
    let gone = storedPaintImages().filter { tree.step(tensorId: $0) == nil }
    for tensorId in gone { setStoredPaint(nil, forImage: tensorId) }
    return gone
  }

  /// What a Draw entry was painted on (`HistoryStore.drawBase`), under `atelier_draw_<entry key>`
  /// as `DrawRecord` JSON: the entry's own image has the paint baked in, so this is how opening it
  /// gets back the picture underneath with the paint as a layer that can still be changed.
  func storedDrawRecord(forEntry key: Int64) -> DrawRecord? {
    workspace.dictionary[Self.drawKeyPrefix + String(key), String.self]
      .flatMap { try? JSONDecoder().decode(DrawRecord.self, from: Data($0.utf8)) }
  }

  /// Keeps `record` for the Draw entry `key`; nil removes it.
  func setStoredDrawRecord(_ record: DrawRecord?, forEntry key: Int64) {
    workspace.dictionary[Self.drawKeyPrefix + String(key), String.self] =
      record.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) }
  }

  /// Removes the records of Draw entries no step is any more (deleted), and of those whose base
  /// image is gone: a later image could be given its tensor id. Returns their keys.
  @discardableResult
  func pruneStoredDrawRecords(keeping tree: ProjectTree) -> [Int64] {
    let gone = workspace.dictionary.keys.filter { $0.hasPrefix(Self.drawKeyPrefix) }
      .compactMap { Int64($0.dropFirst(Self.drawKeyPrefix.count)) }
      .filter { key in
        tree.step(tensorId: key) == nil || storedDrawRecord(forEntry: key).map { tree.step(tensorId: $0.baseTensorId) == nil } ?? true
      }
    for key in gone { setStoredDrawRecord(nil, forEntry: key) }
    return gone
  }

  /// A Draw entry's base: the image it was painted on (its tensor and pixel size, to tell it from
  /// another image given the same tensor id later), the paint in its pixels, and how the entry's
  /// image faded it (`CanvasPaint.Fade`, nil for none), which a run from it must match.
  nonisolated struct DrawRecord: Codable, Hashable, Sendable {
    var baseTensorId: Int64
    var paint: CanvasPaint
    var width: Int?
    var height: Int?
    var fade: CanvasPaint.Fade?

    /// Whether `image` can be the base: the size recorded, if any.
    func fits(_ image: CGImage) -> Bool {
      (width ?? image.width) == image.width && (height ?? image.height) == image.height
    }
  }

  /// Whether the image's mask was hidden (Show/Hide Mask, `CreateModel.layersHidden`), under
  /// `atelier_layershidden_<image tensor id>` beside its mask: present when hidden.
  func storedLayersHidden(forImage tensorId: Int64) -> Bool {
    workspace.dictionary[Self.layersHiddenKeyPrefix + String(tensorId), String.self] != nil
  }

  func setStoredLayersHidden(_ hidden: Bool, forImage tensorId: Int64) {
    workspace.dictionary[Self.layersHiddenKeyPrefix + String(tensorId), String.self] = hidden ? "1" : nil
  }

  /// Removes the hidden flags of images no step shows any more. Returns those images.
  @discardableResult
  func pruneStoredLayersHidden(keeping tree: ProjectTree) -> [Int64] {
    let gone = workspace.dictionary.keys.filter { $0.hasPrefix(Self.layersHiddenKeyPrefix) }
      .compactMap { Int64($0.dropFirst(Self.layersHiddenKeyPrefix.count)) }.filter { tree.step(tensorId: $0) == nil }
    for tensorId in gone { setStoredLayersHidden(false, forImage: tensorId) }
    return gone
  }

  private static let layersHiddenKeyPrefix = "atelier_layershidden_"
  private static let drawKeyPrefix = "atelier_draw_"
  private static let paintKeyPrefix = "atelier_paint_"
  private static func paintKey(_ tensorId: Int64) -> String { paintKeyPrefix + String(tensorId) }

  /// A Draw Things canvas's painted mask, for the step whose image is `tensorId`, as one bitmap
  /// stroke in the composited image's pixels (`Self.paintedMask`); nil when no layer paints.
  /// Read-only: Atelier keeps its own masks as `storedMask`.
  func layerMask(tensorId: Int64) -> CanvasMask? {
    guard let layers = canvasLayers(imageTensorId: tensorId), layers.contains(where: { $0.maskId > 0 }),
          let drawn = compositeLayers(layers)
    else { return nil }
    return Self.paintedMask(drawn)
  }

  /// Where Draw Things' layers are painted with its inpainting brush, laid out as `composite` lays
  /// them out: a pixel is painted where any layer's mask code there is other than 0 or 3
  /// (`CanvasMask.Stored`; the brush writes 0xF9, code 1), the mask read nearest-neighbour at the
  /// layer's size as `masked` reads it. One bitmap stroke at the composite's size for `density`
  /// (`canvasSize`), nil when nothing is painted.
  static func paintedMask(_ layers: [CompositeLayer], density: Int = 120) -> CanvasMask? {
    guard let size = canvasSize(layers, density: density) else { return nil }
    let (union, density, width, height) = (size.union, size.scale, size.width, size.height)
    var painted = [UInt8](repeating: 0, count: width * height)
    for layer in layers {
      let rect = units(layer)
      let drawn = CGRect(
        x: (rect.minX - union.minX) * density, y: (rect.minY - union.minY) * density,
        width: rect.width * density, height: rect.height * density)
      let x0 = max(Int(drawn.minX.rounded()), 0), x1 = min(Int(drawn.maxX.rounded()), width)
      let y0 = max(Int(drawn.minY.rounded()), 0), y1 = min(Int(drawn.maxY.rounded()), height)
      guard x0 < x1, y0 < y1,
            let mask = layer.mask, layer.maskWidth > 0, layer.maskHeight > 0,
            mask.count >= layer.maskWidth * layer.maskHeight
      else { continue }
      for y in y0..<y1 {
        let my = min(max(Int((Double(y) + 0.5 - drawn.minY) / drawn.height * Double(layer.maskHeight)), 0), layer.maskHeight - 1)
        for x in x0..<x1 {
          let mx = min(max(Int((Double(x) + 0.5 - drawn.minX) / drawn.width * Double(layer.maskWidth)), 0), layer.maskWidth - 1)
          let code = mask[my * layer.maskWidth + mx] & 7
          if code != 0, code != 3 { painted[y * width + x] = 255 }
        }
      }
    }
    guard painted.contains(255), let png = CanvasMask.grayPNG(painted, width: width, height: height) else { return nil }
    return CanvasMask(strokes: [CanvasMask.Stroke(kind: .bitmap, points: [.zero], bitmap: png)])
  }

  /// The image layer's tensor: from the canvas layers when stored (the top one with a tensor), else
  /// the node's own field.
  private func imageTensorId(of node: TensorHistoryNode) -> Int64? {
    if node.dataStored > 0 {
      let layers = workspace.fetch(for: Layer.self).where(
        Layer.lineage == node.lineage && Layer.logicalTime == node.logicalTime,
        orderBy: [Layer.index.descending])
      return layers.first(where: { $0.tensorId > 0 })?.tensorId
    }
    return node.tensorId > 0 ? node.tensorId : nil
  }

  static func sidecar(for node: TensorHistoryNode) -> HistoryStore.Sidecar {
    let size = ProjectMapping.size(of: node)
    let profile = ProjectMapping.Profile(node.profileData)
    return HistoryStore.Sidecar(
      createdAt: Date(timeIntervalSince1970: Double(node.wallClock) / 1_000_000),
      durationSeconds: node.generationTime,
      prompt: node.textPrompt ?? "",
      negativePrompt: node.negativeTextPrompt ?? "",
      model: node.model ?? "",
      seed: node.seed,
      width: size.width,
      height: size.height,
      steps: Int(node.steps),
      guidanceScale: node.guidanceScale,
      shift: node.shift,
      sampler: String(describing: DataModels.SamplerType(rawValue: node.sampler.rawValue) ?? .dPMPP2MKarras),
      resolutionDependentShift: node.resolutionDependentShift,
      hiresFix: node.hiresFix,
      configuration: ProjectMapping.dump(of: node),
      timings: profile.flatMap(GenerationTimings.init(profile:)),
      refine: profile?.refine,
      colorMatch: profile?.colorMatch,
      edit: profile?.edit,
      depthMap: profile?.depthMap,
      snapback: profile?.snapback,
      agentJobID: profile?.agentJobId
    )
  }

  /// The JPEG preview Draw Things shows for a step; `half` is the smaller one used in grids.
  func thumbnail(previewId: Int64, half: Bool) -> CGImage? {
    guard let data = thumbnailData(previewId: previewId, half: half),
          let source = CGImageSourceCreateWithData(data as CFData, nil)
    else { return nil }
    return CGImageSourceCreateImageAtIndex(source, 0, nil)
  }

  /// The preview's stored bytes (JPEG), as they are, for the gallery to send without decoding.
  func thumbnailData(previewId: Int64, half: Bool) -> Data? {
    let data: [UInt8]?
    if half {
      data = workspace.fetch(for: ThumbnailHistoryHalfNode.self).where(
        ThumbnailHistoryHalfNode.id == previewId
      ).first?.data
    } else {
      data = workspace.fetch(for: ThumbnailHistoryNode.self).where(
        ThumbnailHistoryNode.id == previewId
      ).first?.data
    }
    guard let data, !data.isEmpty else { return nil }
    return Data(data)
  }

  /// The full-resolution image tensor.
  func tensor(id: Int64) -> Tensor<FloatType>? {
    tensor(named: "tensor_history_\(id)")
  }

  /// Set for a read the canvas may stop wanting (`CreateModel.show`). Decoding a large image
  /// (fpzip, for an upscale) takes seconds and can't be stopped once it starts, so such a read
  /// opens the store on its own, outside `storeAccess`: the image clicked next doesn't wait for
  /// it. A read that's already cancelled skips the decode.
  @TaskLocal static var isCanvasRead = false

  func tensor(named name: String) -> Tensor<FloatType>? {
    if Self.isCanvasRead {
      guard !Task.isCancelled else { return nil }
      var tensor: Tensor<FloatType>?
      DynamicGraph().openStore(url.path, flags: [.readOnly]) {
        tensor = $0.read(name, codec: [.fpzip, .zip]).map { Tensor<FloatType>(from: $0) }
      }
      return tensor
    }
    return storeAccess.withLock { _ in
      var tensor: Tensor<FloatType>?
      graph.openStore(url.path, flags: [.readOnly]) {
        tensor = $0.read(name, codec: [.fpzip, .zip]).map { Tensor<FloatType>(from: $0) }
      }
      return tensor
    }
  }

  /// A step's moodboard images and weights, in order.
  func moodboard(at id: StepID) -> [(image: CGImage, weight: Float)] {
    moodboardImages(at: id).map { ($0.image, $0.weight) }
  }

  /// A step's moodboard images, weights and `shuffle_<id>` tensors, in order.
  func moodboardImages(at id: StepID) -> [(image: CGImage, weight: Float, shuffleId: Int64)] {
    moodboardImages(of: moodboardRows(at: id))
  }

  private func moodboardRows(at id: StepID) -> [(shuffleId: Int64, weight: Float)] {
    workspace.fetch(for: TensorMoodboardData.self).where(
      TensorMoodboardData.lineage == id.lineage && TensorMoodboardData.logicalTime == id.logicalTime,
      orderBy: [TensorMoodboardData.index.ascending]
    ).map { ($0.shuffleId, $0.weight) }
  }

  private func moodboardImages(of rows: [(shuffleId: Int64, weight: Float)]) -> [(image: CGImage, weight: Float, shuffleId: Int64)] {
    rows.compactMap { row in
      tensor(named: "shuffle_\(row.shuffleId)").flatMap(ImageTensor.cgImage(from:)).map {
        ($0, row.weight, row.shuffleId)
      }
    }
  }

  /// The whole moodboard of the step `id`, which `key` finds (its image, or an input entry's key):
  /// its images (`moodboardImages(at:)`) and its clips and audio files (`moodboardMedia(at:)`). A
  /// save can renumber steps at any time (`append`), so where `id` isn't that step it's looked up
  /// by `key` in the whole tree, in the snapshot its rows are read in. `fullPictures` are the
  /// images' full-size copies, by `shuffle_<id>` (`fullPicture(_:)` reads them). Nil when it's gone.
  func moodboard(at id: StepID, key: Int64) -> (
    images: [(image: CGImage, weight: Float, shuffleId: Int64)],
    media: [(record: ProjectMapping.MoodboardMediaRecord, audio: Tensor<Float>?)],
    fullPictures: [Int64: FullPicture.Record]
  )? {
    // The tensors keep their names, so they're read outside the snapshot.
    guard let found = moodboardRecord(at: id, key: key) else { return nil }
    var fullPictures: [Int64: FullPicture.Record] = [:]
    for full in found.fullPictures where found.rows.indices.contains(full.index) {
      fullPictures[found.rows[full.index].shuffleId] = full.picture
    }
    return (moodboardImages(of: found.rows), moodboardMedia(of: found.records), fullPictures)
  }

  /// What's recorded of the moodboard of the step `key` finds, `id` when that's still it.
  private func moodboardRecord(at id: StepID, key: Int64) -> (
    rows: [(shuffleId: Int64, weight: Float)], records: [ProjectMapping.MoodboardMediaRecord],
    fullPictures: [ProjectMapping.FullPictureRecord]
  )? {
    workspace.fetchWithinASnapshot {
      () -> (
        rows: [(shuffleId: Int64, weight: Float)], records: [ProjectMapping.MoodboardMediaRecord],
        fullPictures: [ProjectMapping.FullPictureRecord]
      )? in
      let here = ProjectTree(
        nodes: Array(
          workspace.fetch(for: TensorHistoryNode.self).where(
            TensorHistoryNode.lineage == id.lineage && TensorHistoryNode.logicalTime == id.logicalTime)),
        layers: Array(workspace.fetch(for: Layer.self).where(Layer.lineage == id.lineage && Layer.logicalTime == id.logicalTime)),
        items: false)
      guard let step = here.steps(tensorId: key).contains(id) ? id : readTree(items: false).step(tensorId: key)
      else { return nil }
      return (moodboardRows(at: step), moodboardRecords(at: step), fullPictureRecords(at: step))
    }
  }

  /// The first moodboard picture with weight the step `id` went in with, which `key` finds as
  /// `moodboard(at:key:)` does, with its full-size copy when the project has it; nil when there's
  /// none, or that very picture can't be read: the next one isn't what the step was made from.
  func firstReference(at id: StepID, key: Int64) -> (image: CGImage, weight: Float, full: FullPicture.Stored?)? {
    guard let found = moodboardRecord(at: id, key: key), let index = found.rows.firstIndex(where: { $0.weight > 0 }),
          let row = moodboardImages(of: [found.rows[index]]).first
    else { return nil }
    let record = found.fullPictures.first { $0.index == index }
    return (row.image, row.weight, record.flatMap { fullPicture($0.picture) })
  }

  /// The sizes of the moodboard picture `firstReference(at:key:)` gives, as the model got it, and of
  /// the image `image`, reading neither; nil when either isn't there.
  func referenceSizes(at id: StepID, key: Int64, image: Int64) -> (given: (width: Int, height: Int), image: (width: Int, height: Int))? {
    guard let row = moodboardRecord(at: id, key: key)?.rows.first(where: { $0.weight > 0 }) else { return nil }
    return storeAccess.withLock { _ in
      var sizes: (given: (width: Int, height: Int), image: (width: Int, height: Int))?
      graph.openStore(url.path, flags: [.readOnly]) { store in
        func size(_ name: String) -> (width: Int, height: Int)? {
          store.read(like: name).flatMap { $0.shape.count == 4 ? ($0.shape[2], $0.shape[1]) : nil }
        }
        if let given = size("shuffle_\(row.shuffleId)"), let made = size("tensor_history_\(image)") { sizes = (given, made) }
      }
      return sizes
    }
  }

  /// The full-size moodboard picture `record` names (`ProjectMapping.FullPictureRecord`); nil when
  /// it's gone, or isn't the one recorded.
  func fullPicture(_ record: FullPicture.Record) -> FullPicture.Stored? {
    let name = ProjectMapping.FullPictureRecord.tensorName(record)
    let png = storeAccess.withLock { _ -> Data? in
      var png: Data?
      graph.openStore(url.path, flags: [.readOnly]) { store in
        // Its size first, which reads none of it.
        guard let shape = store.read(like: name)?.shape, shape.count == 1, (1...FullPicture.maximumBytes).contains(shape[0]),
              let stored = store.read(name), stored.dataType == .UInt8, stored.shape == shape
        else { return }
        let tensor = Tensor<UInt8>(stored)
        png = tensor.withUnsafeBytes { Data($0.prefix(shape[0])) }
      }
      return png
    }
    return png.map(FullPicture.mapped).flatMap { FullPicture.validated($0, record) }
  }

  /// The item's image: an entry's is its canvas's, none for an empty one. A sketch's has its
  /// strokes baked in (`sketchImage`), as its tile shows it.
  func image(for item: HistoryItem) -> CGImage? {
    guard let tensorId = item.imageTensorId, let image = image(tensorId: tensorId) else { return nil }
    return item.isSketch ? sketchImage(image, tensorId: tensorId) : image
  }

  /// A sketch's `base` with the paint layer kept for it (`storedPaint`) baked in, unfaded; the base
  /// itself when it has none, or when the stored layer doesn't hold up for an image of this size
  /// (`CanvasPaint.validated`): it's read from the file, so it's checked before it's drawn.
  func sketchImage(_ base: CGImage, tensorId: Int64) -> CGImage {
    guard let paint = storedPaint(forImage: tensorId)?.validated(width: base.width, height: base.height), paint.mayHaveColor
    else { return base }
    return paint.baked(onto: base) ?? base
  }

  /// The pixel size of the image `tensorId` as a layer row records it at its own density (an
  /// Imported entry's image), without decoding it; nil when no such row has it.
  func layerSize(tensorId: Int64) -> (width: Int, height: Int)? {
    workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId)
      .first { $0.scaleFactorBy120 == 120 && $0.width > 0 && $0.height > 0 }
      .map { (Int($0.width), Int($0.height)) }
  }

  /// Whether the step whose image is `tensorId` is a sketch (`ProjectMapping.Profile.sketch`).
  func isSketch(imageTensorId tensorId: Int64) -> Bool {
    sketchNode(imageTensorId: tensorId) != nil
  }

  /// The sketch step whose image is `tensorId`, found by its image's layer row and its own node
  /// (an Imported entry keeps its image as one layer), without reading every step.
  private func sketchNode(imageTensorId tensorId: Int64) -> TensorHistoryNode? {
    for layer in workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId) {
      guard let node = workspace.fetch(for: TensorHistoryNode.self).where(
        TensorHistoryNode.lineage == layer.lineage && TensorHistoryNode.logicalTime == layer.logicalTime
      ).first, node.reason == .imported, ProjectMapping.Profile(node.profileData)?.sketch == true
      else { continue }
      return node
    }
    return nil
  }

  /// Keeps a sketch's strokes as it's drawn on: its tile (its `thumbnail_history` rows, both sizes)
  /// becomes `thumbnail`, the sketch with its strokes baked in, and `paint` its paint layer
  /// (`storedPaint`). Only those change: the step, its image tensor (which Mask entries and runs
  /// from it share) and its preview id stay, so nothing is renumbered. Whether it's still a sketch
  /// (not deleted meanwhile) is checked in the tile's own transaction; nothing is written when the
  /// project is closed, the step is gone or isn't a sketch, or another step shows the same
  /// preview (the paint is still kept then). A delete landing between the tile and the paint takes
  /// the paint back off. Returns the preview id rewritten, nil when no tile was.
  @concurrent func saveSketch(_ paint: CanvasPaint?, thumbnail: CGImage, forImage tensorId: Int64) async -> Int64? {
    guard isOpen else { return nil }
    let full = ImageTensor.jpeg(thumbnail, quality: 0.75)
    let half = ImageTensor.jpeg(ImageTensor.downsampled(thumbnail) ?? thumbnail, quality: 0.5)
    guard let full, let half else { return nil }
    let workspace = workspace
    // Whether it's a sketch, and the preview rewritten (none when another step shows it too).
    let found = Mutex<(isSketch: Bool, previewId: Int64?)>((false, nil))
    let succeeded = await withCheckedContinuation { continuation in
      workspace.performChanges([TensorHistoryNode.self, Layer.self, ThumbnailHistoryNode.self, ThumbnailHistoryHalfNode.self]) { transaction in
        guard let node = self.sketchNode(imageTensorId: tensorId) else { return }
        found.withLock { $0.isSketch = true }
        guard node.previewId != 0,
              workspace.fetch(for: TensorHistoryNode.self).where(TensorHistoryNode.previewId == node.previewId).count == 1
        else { return }
        transaction.try(
          submit: ThumbnailHistoryNodeChangeRequest.upsertRequest(ThumbnailHistoryNode(id: node.previewId, data: full)))
        transaction.try(
          submit: ThumbnailHistoryHalfNodeChangeRequest.upsertRequest(ThumbnailHistoryHalfNode(id: node.previewId, data: half)))
        found.withLock { $0.previewId = node.previewId }
      } completionHandler: { continuation.resume(returning: $0) }
    }
    // The paint is kept for a sketch even when its tile couldn't be rewritten.
    let result = found.withLock { $0 }
    guard succeeded, result.isSketch, isOpen else { return nil }
    let previewId = result.previewId
    setStoredPaint(paint, forImage: tensorId)
    if sketchNode(imageTensorId: tensorId) == nil {
      // Unless another step still shows the image (a Mask entry on the sketch), as pruning keeps it.
      if workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId).isEmpty { setStoredPaint(nil, forImage: tensorId) }
      return nil
    }
    return previewId
  }

  /// The full-resolution image of a step, if it has one.
  func image(at id: StepID) -> CGImage? {
    imageTensorId(at: id).flatMap { image(tensorId: $0) }
  }

  /// The image of the step whose image layer is `tensorId`: for a step of several layers (a
  /// merged refine, or a Draw Things canvas), all of them composited (`Self.composite`) at
  /// `density` (`scale_factor_by_120`: 120 is one pixel per canvas unit, the image's own size;
  /// `Self.finestDensity` keeps its finest layer's detail). The canvas, masks and placement work
  /// at 120; full detail is for showing and exporting.
  func image(tensorId: Int64, density: Int = 120) -> CGImage? {
    if let layers = canvasLayers(imageTensorId: tensorId), let drawn = compositeLayers(layers),
       let composite = Self.composite(drawn, density: density)
    {
      return composite
    }
    return tensor(id: tensorId).flatMap(ImageTensor.cgImage(from:))
  }

  /// A clip frame for playback (`ClipPlayback`): read through a store opened for it alone, like
  /// a canvas read, so several frames decode at once instead of one after another behind
  /// `storeAccess`, and a read the player no longer wants is skipped.
  func clipFrame(tensorId: Int64) -> CGImage? {
    Self.$isCanvasRead.withValue(true) { image(tensorId: tensorId) }
  }

  /// Whether the step whose image is `tensorId` has a layer finer than its image's own pixels (a
  /// zoomed refine, or a Draw Things upscale), so a full-detail read differs from the image.
  func hasDetail(tensorId: Int64) -> Bool {
    canvasLayers(imageTensorId: tensorId)?.contains { $0.scaleFactorBy120 > 120 } == true
  }

  /// The layers of the step whose image is `tensorId` that the image (at 120) loses detail of, to
  /// draw over it at their own resolution where the canvas is zoomed in (`Self.detailLayers`).
  /// Empty for a step with none.
  func detailLayers(tensorId: Int64) -> [DetailLayer] {
    guard let layers = canvasLayers(imageTensorId: tensorId),
          let start = layers.firstIndex(where: { $0.scaleFactorBy120 > 120 }),
          let drawn = compositeLayers(Array(layers[start...]))
    else { return [] }
    // Placed on the whole canvas's union, from the rows (only the detail is decoded).
    let union = layers.dropFirst().reduce(Self.units(layers[0])) { $0.union(Self.units($1)) }
    return drawn.compactMap { layer in
      Self.masked(layer).map {
        DetailLayer(image: $0, rect: Self.units(layer).offsetBy(dx: -union.minX, dy: -union.minY))
      }
    }
  }

  /// Layer rows read for compositing; nil when any tensor is missing.
  private func compositeLayers(_ layers: [Layer]) -> [CompositeLayer]? {
    let drawn: [CompositeLayer] = layers.compactMap { layer in
      guard let image = tensor(id: layer.tensorId).flatMap(ImageTensor.cgImage(from:)) else { return nil }
      let mask = layer.maskId > 0 ? self.mask(id: layer.maskId) : nil
      return CompositeLayer(
        image: image, mask: mask?.codes, maskWidth: mask?.width ?? 0, maskHeight: mask?.height ?? 0,
        x: Int(layer.x), y: Int(layer.y), scaleFactorBy120: Int(layer.scaleFactorBy120))
    }
    return drawn.count == layers.count ? drawn : nil
  }

  /// The layers, bottom to top, of the step whose image (top) layer is `tensorId`, when they're
  /// more than one plain image at the origin; nil for a plain step.
  private func canvasLayers(imageTensorId tensorId: Int64) -> [Layer]? {
    for row in workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId) {
      let layers = workspace.fetch(for: Layer.self).where(
        Layer.lineage == row.lineage && Layer.logicalTime == row.logicalTime && Layer.tensorId > 0,
        orderBy: [Layer.index.ascending])
      guard layers.last?.tensorId == tensorId else { continue }
      let plain = layers.count == 1
        && layers[0].maskId == 0 && layers[0].x == 0 && layers[0].y == 0 && layers[0].scaleFactorBy120 == 120
      return plain ? nil : Array(layers)
    }
    return nil
  }

  /// The layers of the step whose image is `tensorId`, bottom to top, for checks: ids, place in
  /// units, size in the tensor's pixels and density (`scale_factor_by_120`).
  func layerSummary(tensorId: Int64) -> [(
    tensorId: Int64, maskId: Int64, x: Int32, y: Int32, width: Int32, height: Int32, scale: Int32
  )] {
    for row in workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId) {
      let layers = workspace.fetch(for: Layer.self).where(
        Layer.lineage == row.lineage && Layer.logicalTime == row.logicalTime, orderBy: [Layer.index.ascending])
      if layers.last?.tensorId == tensorId {
        return layers.map { ($0.tensorId, $0.maskId, $0.x, $0.y, $0.width, $0.height, $0.scaleFactorBy120) }
      }
    }
    return []
  }

  /// The step's own `scale_factor_by_120` (the top layer's density), for checks.
  func stepScale(tensorId: Int64) -> Int32? {
    for row in workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId) {
      if let node = workspace.fetch(for: TensorHistoryNode.self).where(
        TensorHistoryNode.lineage == row.lineage && TensorHistoryNode.logicalTime == row.logicalTime
      ).first {
        return node.scaleFactorBy120
      }
    }
    return nil
  }

  /// A layer's mask (`binary_mask_<id>`, `[height, width]` codes).
  private func mask(id: Int64) -> (codes: [UInt8], width: Int, height: Int)? {
    storeAccess.withLock { _ in
      var mask: (codes: [UInt8], width: Int, height: Int)?
      graph.openStore(url.path, flags: [.readOnly]) {
        guard let tensor = $0.read("binary_mask_\(id)", codec: [.fpzip, .zip]).map({ Tensor<UInt8>($0) }),
              tensor.shape.count == 2
        else { return }
        let height = tensor.shape[0], width = tensor.shape[1]
        let codes = tensor.withUnsafeBytes { Array($0.bindMemory(to: UInt8.self).prefix(width * height)) }
        mask = (codes, width, height)
      }
      return mask
    }
  }

  /// One layer of a canvas: its image, mask codes, and position in canvas units.
  struct CompositeLayer {
    var image: CGImage
    var mask: [UInt8]?
    var maskWidth: Int
    var maskHeight: Int
    var x: Int
    var y: Int
    var scaleFactorBy120: Int
  }

  /// A full-detail read's density: its finest layer's (`canvasSize` never goes past that).
  static let finestDensity = Int.max

  /// The most pixels a canvas finer than its image may have: an iPad has much less memory.
  #if os(iOS)
    static let fullDetailPixels: Double = 64 * 1024 * 1024
  #else
    static let fullDetailPixels: Double = 256 * 1024 * 1024
  #endif

  /// A layer row's rectangle in canvas units, from its fields alone (nothing decoded).
  private static func units(_ row: Layer) -> CGRect {
    let scale = Double(max(row.scaleFactorBy120, 1)) / 120
    return CGRect(x: Double(row.x), y: Double(row.y), width: Double(row.width) / scale, height: Double(row.height) / scale)
  }

  /// A layer's rectangle in canvas units: (x, y, width·120/s, height·120/s), as
  /// `ImageHistoryManager` keeps `TensorData` (width and height in the tensor's pixels,
  /// `scale_factor_by_120` its pixels per unit ×120).
  static func units(_ layer: CompositeLayer) -> CGRect {
    let scale = Double(max(layer.scaleFactorBy120, 1)) / 120
    return CGRect(
      x: Double(layer.x), y: Double(layer.y), width: Double(layer.image.width) / scale,
      height: Double(layer.image.height) / scale)
  }

  /// The canvas the layers make at `density`: their union in units, the pixels per unit, and the
  /// size in pixels. Never finer than the finest layer (more pixels would add no detail), and a
  /// finer canvas than the image's own stays within 16384 pixels a side and `fullDetailPixels`,
  /// coarser if need be (a 4× refine of a large image is a lot of memory, on an iPad above all).
  /// Nil when empty or impossibly large.
  static func canvasSize(_ layers: [CompositeLayer], density: Int = 120) -> (
    union: CGRect, scale: Double, width: Int, height: Int
  )? {
    guard let first = layers.first else { return nil }
    let union = layers.dropFirst().reduce(units(first)) { $0.union(units($1)) }
    guard union.width > 0, union.height > 0 else { return nil }
    let finest = layers.map(\.scaleFactorBy120).max() ?? 120
    var by120 = max(min(density, finest), 1)
    if by120 > 120 {
      let limit = min(
        16384 / union.width, 16384 / union.height, (fullDetailPixels / (union.width * union.height)).squareRoot())
      by120 = max(min(by120, Int((limit * 120).rounded(.down))), 120)
    }
    let scale = Double(by120) / 120
    let width = Int((union.width * scale).rounded(.up)), height = Int((union.height * scale).rounded(.up))
    guard width > 0, height > 0, width <= 32768, height <= 32768 else { return nil }
    return (union, scale, width, height)
  }

  /// Layers composited as Draw Things draws its canvas: each covers its `units` rectangle, drawn
  /// in order bottom to top, its mask's codes giving its alpha (0 and 3 opaque, any other
  /// `byte & 0xF8`, `ImageConverter.image(from:scaleFactor:binaryMask:)`, the mask read
  /// nearest-neighbour at the layer's size). The result spans the layers' union at `density`
  /// (`canvasSize`; 120 is 1 pixel per unit, the image's own size); what no layer covers is
  /// transparent.
  static func composite(_ layers: [CompositeLayer], density: Int = 120) -> CGImage? {
    guard let size = canvasSize(layers, density: density) else { return nil }
    let (union, density, width, height) = (size.union, size.scale, size.width, size.height)
    guard let context = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    for layer in layers {
      guard let image = masked(layer) else { continue }
      let rect = units(layer)
      let drawn = CGRect(
        x: (rect.minX - union.minX) * density, y: (rect.minY - union.minY) * density,
        width: rect.width * density, height: rect.height * density)
      context.draw(
        image, in: CGRect(x: drawn.minX, y: Double(height) - drawn.maxY, width: drawn.width, height: drawn.height))
    }
    return context.makeImage()
  }

  /// A layer drawn over the image where the canvas shows more pixels than the image has: its
  /// image (mask applied) and its rectangle in the image's pixels.
  struct DetailLayer: @unchecked Sendable {
    var image: CGImage
    var rect: CGRect
  }

  /// The layers from the lowest one finer than 120 to the top, masked, each placed in the
  /// composite's pixels at 120 (`composite`'s union from its top left). Drawn in order over that
  /// composite, they give its finer detail at any zoom; layers above a fine one come too, so they
  /// still cover it as they do in the composite.
  static func detailLayers(_ layers: [CompositeLayer]) -> [DetailLayer] {
    guard let start = layers.firstIndex(where: { $0.scaleFactorBy120 > 120 }),
          let union = canvasSize(layers)?.union
    else { return [] }
    return layers[start...].compactMap { layer in
      masked(layer).map { DetailLayer(image: $0, rect: units(layer).offsetBy(dx: -union.minX, dy: -union.minY)) }
    }
  }

  /// A layer's image with its mask's alpha applied.
  private static func masked(_ layer: CompositeLayer) -> CGImage? {
    guard let mask = layer.mask, layer.maskWidth > 0, layer.maskHeight > 0 else { return layer.image }
    let width = layer.image.width, height = layer.image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
      guard let context = CGContext(
        data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.draw(layer.image, in: CGRect(x: 0, y: 0, width: width, height: height))
      return true
    }
    guard drawn else { return nil }
    let scaleY = Double(layer.maskHeight) / Double(height), scaleX = Double(layer.maskWidth) / Double(width)
    for y in 0..<height {
      let my = min(max(Int(((Double(y) + 0.5) * scaleY - 0.5).rounded()), 0), layer.maskHeight - 1)
      for x in 0..<width {
        let mx = min(max(Int(((Double(x) + 0.5) * scaleX - 0.5).rounded()), 0), layer.maskWidth - 1)
        let alpha = CanvasMask.Stored.alpha(mask[my * layer.maskWidth + mx])
        guard alpha != 255 else { continue }
        let index = (y * width + x) * 4
        for c in 0..<4 { rgba[index + c] = UInt8((Int(rgba[index + c]) * Int(alpha)) / 255) }
      }
    }
    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// A step's `profile_data`, decoded (and checked, `ProjectMapping.Profile`).
  func profile(at id: StepID) -> ProjectMapping.Profile? {
    workspace.fetch(for: TensorHistoryNode.self).where(
      TensorHistoryNode.lineage == id.lineage && TensorHistoryNode.logicalTime == id.logicalTime
    ).first.flatMap { ProjectMapping.Profile($0.profileData) }
  }

  /// A step's image tensor, if it has one.
  func imageTensorId(at id: StepID) -> Int64? {
    workspace.fetch(for: TensorHistoryNode.self).where(
      TensorHistoryNode.lineage == id.lineage && TensorHistoryNode.logicalTime == id.logicalTime
    ).first.flatMap(imageTensorId(of:))
  }

  /// A clip's soundtrack, or the audio file a run took: an `audio_<id>` tensor, PCM in
  /// [channels, samples] order.
  func audio(id: Int64) -> Tensor<Float>? {
    storeAccess.withLock { _ in
      var audio: Tensor<Float>?
      graph.openStore(url.path, flags: [.readOnly]) {
        audio = $0.read("audio_\(id)", codec: [.fpzip, .zip]).map { Tensor<Float>(from: $0) }
      }
      return audio
    }
  }

  // MARK: - Writing

  /// Appends an image as a new step after the step whose image is `parentTensorId` (the newest
  /// step when nil or gone): the tensor, the step, its canvas layer, its moodboard and both
  /// thumbnails. `generated` false records an image brought in from outside, as Draw Things'
  /// Imported steps. `inputTensorId` marks a step generated from the canvas, its parent.
  ///
  /// After the newest step this is a plain append on its lineage. After any other step it forks
  /// as `ImageHistoryManager.pushHistory` does (the canvas always holds an image, so it never
  /// overwrites): the new step starts a lineage above all others, at the parent's step number
  /// plus one. When the parent isn't on the greatest lineage at its step number, its whole
  /// lineage is renumbered first, earlier steps to two above the old greatest lineage and the
  /// rest to one above, and the new step goes on the higher one. Draw Things' parent rule no
  /// longer holds after that, so every step records its parent's tensor in `profile_data`, and
  /// the first fork records it for older steps that don't yet. All in one transaction.
  @concurrent func append(
    tensor: Tensor<FloatType>, model: String, prompt: String, negativePrompt: String,
    seed: UInt32, settings: [String: JSONValue], createdAt: Date, duration: Double,
    timings: GenerationTimings? = nil,
    reason: ProjectFormat.Reason = .generate, generated: Bool = true,
    moodboard: [MoodboardTensor] = [], inputTensorId: Int64? = nil,
    after parentTensorId: Int64? = nil, refined: RefinedStep? = nil,
    colorMatch: ColorMatch.Record? = nil, edit: Edit.Record? = nil, editBlobs: Edit.Blobs = Edit.Blobs(),
    depthMap: DepthMap.Record? = nil, snapback: Snapback.Record? = nil, media: Media.Record? = nil, agentJobID: String? = nil
  ) async throws -> HistoryItem {
    try await append(
      frames: OutputFrames([tensor]), clip: nil, model: model, prompt: prompt, negativePrompt: negativePrompt,
      seed: seed, settings: settings, createdAt: createdAt, duration: duration, timings: timings,
      reason: reason, generated: generated, moodboard: moodboard, inputTensorId: inputTensorId,
      after: parentTensorId, refined: refined, colorMatch: colorMatch, edit: edit.map { ($0, editBlobs) }, depthMap: depthMap,
      snapback: snapback, media: media, agentJobID: agentJobID)
  }

  /// This project's media folder (`Media`).
  var mediaFolder: URL { Media.folder(forProject: url) }

  /// The file an imported video's record names; nil for a name this app doesn't write.
  func mediaURL(_ record: Media.Record) -> URL? { Media.url(of: record, inProject: url) }

  /// A moodboard image going into a step, with its full-size copy when the step keeps it.
  struct MoodboardTensor: Sendable {
    var tensor: Tensor<FloatType>
    var weight: Float
    var full: FullPicture.Stored?
    /// The full-size copy of a picture the step isn't compared with, which it names only when the
    /// project has that copy already.
    var held: FullPicture.Stored?
  }

  /// A video run's clip, beyond its frames.
  struct ClipContent: Sendable {
    var framesPerSecond: Double
    /// The soundtrack, PCM in [channels, samples] order.
    var audio: Tensor<Float>?
    /// The audio file the run took, kept so Use Settings can bring it back.
    var audioInput: Tensor<Float>?
  }

  /// Appends a video as Draw Things' `pushHistory(asClip:)` does: one step per frame, in order on
  /// one lineage after `parentTensorId` (forking there like `append`), each with its image layer
  /// and thumbnails, all sharing a new `clip` row that holds the frame rate, size and soundtrack
  /// (an `audio_<id>` tensor). Returns the first frame's step, which stands for the clip.
  @concurrent func appendClip(
    frames: [Tensor<FloatType>], clip: ClipContent, model: String, prompt: String,
    negativePrompt: String, seed: UInt32, settings: [String: JSONValue], createdAt: Date,
    duration: Double, timings: GenerationTimings? = nil, moodboard: [MoodboardTensor] = [],
    inputTensorId: Int64? = nil, after parentTensorId: Int64? = nil, references: [RunReference] = [],
    agentJobID: String? = nil
  ) async throws -> HistoryItem {
    try await appendClip(
      frames: OutputFrames(frames), clip: clip, model: model, prompt: prompt, negativePrompt: negativePrompt, seed: seed,
      settings: settings, createdAt: createdAt, duration: duration, timings: timings, moodboard: moodboard,
      inputTensorId: inputTensorId, after: parentTensorId, references: references, agentJobID: agentJobID)
  }

  @concurrent func appendClip(
    frames: OutputFrames, clip: ClipContent, model: String, prompt: String,
    negativePrompt: String, seed: UInt32, settings: [String: JSONValue], createdAt: Date,
    duration: Double, timings: GenerationTimings? = nil, moodboard: [MoodboardTensor] = [],
    inputTensorId: Int64? = nil, after parentTensorId: Int64? = nil, references: [RunReference] = [],
    agentJobID: String? = nil
  ) async throws -> HistoryItem {
    try await append(
      frames: frames, clip: clip, model: model, prompt: prompt, negativePrompt: negativePrompt,
      seed: seed, settings: settings, createdAt: createdAt, duration: duration, timings: timings,
      reason: .generate,
      generated: true, moodboard: moodboard, inputTensorId: inputTensorId, after: parentTensorId, refined: nil,
      colorMatch: nil, edit: nil, depthMap: nil, references: references, agentJobID: agentJobID)
  }

  /// What an input entry's canvas holds.
  enum EntryCanvas: @unchecked Sendable {
    case empty
    /// The image of the step whose own image is `tensorId`: that step's layer rows are copied, as
    /// `pushHistory` repeats the canvas's layers on every step, so the tensors are shared, not
    /// written again (a delete keeps a tensor while any layer uses it).
    case step(tensorId: Int64)
    /// An image from outside the project, written as a tensor of its own.
    case image(Tensor<FloatType>)
  }

  /// A moodboard image going into an entry: `shuffleId` reuses a `shuffle_<id>` tensor the project
  /// has, as long as a moodboard row still uses it; otherwise `tensor` is written as a new one.
  struct EntryMood: @unchecked Sendable {
    var shuffleId: Int64?
    var tensor: Tensor<FloatType>
    var weight: Float
    /// The picture at its full size, shared by content (`placeFullPictures`).
    var full: FullPicture.Stored?
  }

  /// A clip or audio file going into an entry's moodboard (`ProjectMapping.MoodboardMediaRecord`),
  /// at `index` on the whole board.
  enum EntryMedia: @unchecked Sendable {
    /// The project's clip whose first frame is `tensorId`: a link, nothing written.
    case clip(tensorId: Int64, index: Int)
    /// Sound as PCM in [channels, samples] order at `sampleRate`, kept as an `audio_<id>` tensor.
    case audio(Tensor<Float>, sampleRate: Int, name: String, index: Int)
    /// An audio file the entry couldn't keep (too long, or it didn't read): its place is recorded,
    /// so opening the entry says it's missing rather than leave it out unseen.
    case leftOut(name: String, index: Int)
  }

  /// What `appendEntry` wrote: the step, what finds it (its key, else its image), its image and
  /// each moodboard image's `shuffle_<id>`, and its clips' and audio files' records.
  struct AppendedEntry: Sendable {
    var id: StepID
    var key: Int64
    var imageTensorId: Int64?
    var shuffleIds: [Int64]
    var media: [ProjectMapping.MoodboardMediaRecord] = []
  }

  /// Appends an input entry after the step `parentKey` names (the newest when nil or gone),
  /// forking as `append` does: a step that isn't generated, with Draw Things' reason for it
  /// (`ImageHistoryManager.pushHistory` records Imported, Moodboard, Clear and Mask steps the same
  /// way), the canvas as its layers, the whole moodboard (weight 0 too) as its moodboard rows, and
  /// `thumbnail` as its previews. `keyed` gives it an `entry_key` to be found by (every kind but
  /// Imported, which is found by its own image); `mask` is kept as `entry_mask`.
  ///
  /// A moodboard image is shared only if a row still uses its tensor when the step is written, in
  /// the same transaction: a delete that let it go first makes this write it again instead.
  ///
  /// `media` (clips and audio files, H3 Ref2VA's) go in `profile_data` (`moodboard_media`); an
  /// audio file is shared with entries holding the same sound (`placeMoodboardAudio`) under the
  /// same rule.
  @concurrent func appendEntry(
    reason: ProjectFormat.Reason, keyed: Bool, canvas: EntryCanvas, mask: CanvasMask?, moodboard: [EntryMood],
    media: [EntryMedia] = [], thumbnail: CGImage?, model: String, prompt: String, negativePrompt: String, seed: UInt32,
    settings: [String: JSONValue], createdAt: Date, after parentKey: Int64?, sketch: Bool = false
  ) async throws -> AppendedEntry {
    for sharing in [true, false] {
      let moods = sharing ? moodboard : moodboard.map { EntryMood(shuffleId: nil, tensor: $0.tensor, weight: $0.weight, full: $0.full) }
      if let appended = try await appendEntryOnce(
        reason: reason, keyed: keyed, canvas: canvas, mask: mask, moodboard: moods, media: media, sharingAudio: sharing,
        thumbnail: thumbnail, model: model,
        prompt: prompt, negativePrompt: negativePrompt, seed: seed, settings: settings, createdAt: createdAt,
        after: parentKey, sketch: sketch)
      {
        return appended
      }
    }
    throw writeFailure
  }

  /// `appendEntry`, or nil, writing nothing, when a moodboard tensor it would share was let go
  /// meanwhile.
  private func appendEntryOnce(
    reason: ProjectFormat.Reason, keyed: Bool, canvas: EntryCanvas, mask: CanvasMask?, moodboard: [EntryMood],
    media: [EntryMedia], sharingAudio: Bool,
    thumbnail: CGImage?, model: String, prompt: String, negativePrompt: String, seed: UInt32,
    settings: [String: JSONValue], createdAt: Date, after parentKey: Int64?, sketch: Bool
  ) async throws -> AppendedEntry? {
    let full = thumbnail.flatMap { ImageTensor.jpeg($0, quality: 0.75) }
    let half = thumbnail.flatMap { ImageTensor.downsampled($0) ?? $0 }.flatMap { ImageTensor.jpeg($0, quality: 0.5) }
    // Moodboard images still used by a row are shared; the rest are written (`addImage`'s band).
    let kept = Set(
      moodboard.compactMap(\.shuffleId).filter {
        workspace.fetch(for: TensorMoodboardData.self).where(TensorMoodboardData.shuffleId == $0).first != nil
      })
    var shuffleIds: [Int64] = []
    var newShuffles: [(name: String, tensor: Tensor<FloatType>)] = []
    for entry in moodboard {
      if let id = entry.shuffleId, kept.contains(id) {
        shuffleIds.append(id)
      } else {
        var id: Int64
        repeat { id = Int64.random(in: 1_600_000_000...1_799_999_999) } while shuffleIds.contains(id)
        shuffleIds.append(id)
        newShuffles.append(("shuffle_\(id)", entry.tensor))
      }
    }
    var newImageTensorId: Int64?
    var written: [String] = []
    do {
      if case .image(let tensor) = canvas {
        let id = Int64.random(in: 100_000_000...299_999_999)
        try writeTensor(tensor, name: "tensor_history_\(id)")
        written.append("tensor_history_\(id)")
        newImageTensorId = id
      }
      if !newShuffles.isEmpty {
        try writeTensors(newShuffles)
        written += newShuffles.map(\.name)
      }
    } catch {
      removeTensors(written)
      throw error
    }
    let placed: (records: [ProjectMapping.MoodboardMediaRecord], reused: Set<Int64>)
    do {
      placed = try placeMoodboardAudio(media, sharing: sharingAudio, written: &written)
    } catch {
      removeTensors(written)
      throw error
    }
    let fullPictures = placeFullPictures(moodboard.map(\.full), written: &written)
    await Self.interruption?(.placed)
    var moodboardPreview: Int64 = 0
    for (entry, shuffleId) in zip(moodboard, shuffleIds) {
      moodboardPreview &+= shuffleId &* Int64((entry.weight * 1000).rounded())
    }
    var imageSize: (width: Int32, height: Int32)?
    if case .image(let tensor) = canvas, tensor.shape.count == 4 {
      imageSize = (Int32(tensor.shape[2]), Int32(tensor.shape[1]))
    }
    let wallClock = Int64(createdAt.timeIntervalSince1970 * 1_000_000)
    let workspace = workspace
    var appended: AppendedEntry?
    var lostShared = false
    let succeeded = await withCheckedContinuation { continuation in
      workspace.performChanges([
        TensorHistoryNode.self, Layer.self, TensorMoodboardData.self, ThumbnailHistoryNode.self,
        ThumbnailHistoryHalfNode.self,
      ]) { transaction in
        let rows = Rows(workspace)
        // The tensors shared are still some row's, now that nothing else can change the rows.
        let used = Set(rows.moods.map(\.shuffleId))
        guard kept.isSubset(of: used) else {
          lostShared = true
          return
        }
        // So are the audio tensors shared: some entry still names each.
        if !placed.reused.isEmpty {
          let named = Set(rows.nodes.flatMap(Self.sharedBoardNames(of:)))
          guard Set(placed.reused.map { "audio_\($0)" }).isSubset(of: named) else {
            lostShared = true
            return
          }
        }
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        // The canvas step's own layers, and the node fields that go with several (`pushHistory`).
        var layers: [Layer] = []
        var source: TensorHistoryNode?
        var imageTensorId = newImageTensorId
        if case .step(let tensorId) = canvas {
          guard let id = tree.step(tensorId: tensorId), let node = rows.byID[id] else { return }
          source = node
          layers = rows.layers.filter { $0.lineage == id.lineage && $0.logicalTime == id.logicalTime }
            .sorted { $0.index < $1.index }
          imageTensorId = tensorId
          // A Draw Things step keeping its image in the node's own field: one layer of it.
          if layers.isEmpty {
            layers = [
              Layer(
                lineage: 0, logicalTime: 0, index: 0, x: 0, y: 0, width: Int32(node.startWidth) * 64,
                height: Int32(node.startHeight) * 64, scaleFactorBy120: 120, tensorId: tensorId),
            ]
          }
        } else if let imageTensorId, let imageSize {
          layers = [
            Layer(
              lineage: 0, logicalTime: 0, index: 0, x: 0, y: 0, width: imageSize.width, height: imageSize.height,
              scaleFactorBy120: 120, tensorId: imageTensorId),
          ]
        }
        var key: Int64?
        if keyed {
          var candidate: Int64
          repeat {
            candidate = Int64.random(in: ProjectMapping.Profile.entryKeys)
          } while tree.step(tensorId: candidate) != nil
          key = candidate
        }
        let previewId = (key ?? imageTensorId ?? 0) &+ moodboardPreview
        let parent = parentKey.flatMap(tree.step(tensorId:)) ?? tree.newest
        var changes = Changes()
        let id: StepID
        if let parent, let newest = tree.newest, parent != newest {
          changes.recordParents(tree, rows)
          id = changes.fork(from: parent, newest: newest, rows)
        } else {
          id = parent.map { StepID(lineage: $0.lineage, logicalTime: $0.logicalTime + 1) }
            ?? StepID(lineage: 0, logicalTime: 0)
        }
        changes.submit(rows, to: transaction)
        let layered = layers.count > 1 || (source?.dataStored ?? 0) > 1
        let step = ProjectMapping.Step(
          lineage: id.lineage, logicalTime: id.logicalTime, model: model, prompt: prompt,
          negativePrompt: negativePrompt, seed: seed, tensorId: imageTensorId ?? 0, previewId: previewId,
          wallClock: wallClock, generationTime: 0, reason: reason, generated: false,
          moodboardCount: moodboard.count, parentTensorId: parent.flatMap { tree.steps[$0]?.key },
          fullPictures: fullPictures, layerCount: Int32(layers.count),
          contentOffset: layered ? source.map { ($0.contentOffsetX, $0.contentOffsetY) } : nil,
          canvasScale: layered ? source?.scaleFactorBy120 : nil, entryKey: key, entryMask: mask, isEntry: true,
          isSketch: sketch && reason == .imported, moodboardMedia: placed.records)
        transaction.try(
          submit: TensorHistoryNodeChangeRequest.upsertRequest(ProjectMapping.node(for: step, settings: settings)))
        for layer in layers {
          var builder = ProjectFormat.TensorDataBuilder(from: layer)
          builder.lineage = id.lineage
          builder.logicalTime = id.logicalTime
          transaction.try(submit: ProjectFormat.TensorDataChangeRequest.upsertRequest(builder.build()))
        }
        for (index, (entry, shuffleId)) in zip(moodboard, shuffleIds).enumerated() {
          transaction.try(
            submit: TensorMoodboardDataChangeRequest.upsertRequest(
              TensorMoodboardData(
                lineage: id.lineage, logicalTime: id.logicalTime, index: Int64(index), shuffleId: shuffleId,
                weight: entry.weight)))
        }
        if let full {
          transaction.try(
            submit: ThumbnailHistoryNodeChangeRequest.upsertRequest(ThumbnailHistoryNode(id: previewId, data: full)))
        }
        if let half {
          transaction.try(
            submit: ThumbnailHistoryHalfNodeChangeRequest.upsertRequest(
              ThumbnailHistoryHalfNode(id: previewId, data: half)))
        }
        appended = AppendedEntry(
          id: id, key: key ?? imageTensorId ?? 0, imageTensorId: imageTensorId, shuffleIds: shuffleIds, media: placed.records)
      } completionHandler: { continuation.resume(returning: $0) }
    }
    if succeeded, lostShared {
      removeTensors(written)
      return nil
    }
    guard succeeded, let appended, appended.key != 0 else {
      removeTensors(written)
      throw writeFailure
    }
    putBackFullPictures(moodboard.compactMap(\.full))
    // As `append`: the new step is the newest.
    setCurrentStep(nil)
    return appended
  }

  /// The records for an entry's clips and audio files (`ProjectMapping.MoodboardMediaRecord`),
  /// writing each audio file as an `audio_<id>` tensor in `MoodboardMediaRecord.audioIds` unless
  /// the store holds the same sound already: as `storeEditBlobs` shares data, an id starts from the
  /// sound's digest and moves up past a tensor holding other sound. With `sharing` false it moves
  /// past one holding the same sound too (the entry that named it went meanwhile, so it may be
  /// going). Returns the ids it shares, which the entry's write checks some entry still names;
  /// names it wrote are added to `written`.
  private func placeMoodboardAudio(
    _ media: [EntryMedia], sharing: Bool, written: inout [String]
  ) throws -> (records: [ProjectMapping.MoodboardMediaRecord], reused: Set<Int64>) {
    var records: [ProjectMapping.MoodboardMediaRecord] = []
    var reused = Set<Int64>()
    var added: [String] = []
    var failed = false
    storeAccess.withLock { _ in
      let opened = withWritableStore { store in
        for item in media {
          switch item {
          case .clip(let tensorId, let index):
            records.append(.clip(tensorId: tensorId, index: index))
          case .leftOut(let name, let index):
            records.append(.leftOut(name: name, index: index))
          case .audio(let samples, let sampleRate, let name, let index):
            let digest = Self.audioDigest(samples)
            let band = ProjectMapping.MoodboardMediaRecord.audioIds
            var id = band.lowerBound + Int64((UInt64(digest.prefix(16), radix: 16) ?? 0) % UInt64(band.count))
            while true {
              let tensorName = "audio_\(id)"
              guard let existing = store.read(tensorName, codec: [.fpzip, .zip]) else {
                store.write(tensorName, tensor: samples, codec: [.fpzip, .zip])
                added.append(tensorName)
                break
              }
              // Written for this very entry (the same sound twice on one board), or shared.
              if added.contains(tensorName) { break }
              if sharing, Self.audioDigest(Tensor<Float>(from: existing)) == digest {
                reused.insert(id)
                break
              }
              id = id == band.upperBound ? band.lowerBound : id + 1
            }
            records.append(.audio(id: id, sampleRate: sampleRate, name: name, index: index))
          }
        }
      }
      failed = !opened && media.contains { if case .audio = $0 { true } else { false } }
    }
    written += added
    if failed { throw writeFailure }
    return (records, reused)
  }

  /// SHA-256 of an audio tensor's shape and samples, as hex: what entries share a sound by.
  nonisolated static func audioDigest(_ samples: Tensor<Float>) -> String {
    var hasher = SHA256()
    hasher.update(data: Data(samples.shape.map(String.init).joined(separator: ",").utf8))
    samples.withUnsafeBytes { hasher.update(bufferPointer: $0) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// A step's moodboard clips and audio files, from its `profile_data`: an input entry's own
  /// (`moodboard_media`), else an H3 Ref2VA run's moodboard entries (`ref2va_references`, at their
  /// places among its pictures). Empty for steps without, read without decoding the profile of a
  /// step that names neither.
  fileprivate static func moodboardMedia(of node: TensorHistoryNode) -> [ProjectMapping.MoodboardMediaRecord] {
    let bytes = node.profileData
    guard contains(bytes, "moodboard_media") || contains(bytes, "ref2va_references"), let profile = ProjectMapping.Profile(bytes)
    else { return [] }
    return profile.moodboardMedia ?? profile.ref2vaReferences.map(ProjectMapping.Ref2VAReferenceRecord.boardMedia) ?? []
  }

  /// The full-size moodboard pictures a step names, read without decoding the profile of a step that
  /// names none.
  private static func fullPictures(of node: TensorHistoryNode) -> [ProjectMapping.FullPictureRecord] {
    guard contains(node.profileData, "moodboard_full") else { return [] }
    return ProjectMapping.Profile(node.profileData)?.moodboardFull ?? []
  }

  private func fullPictureRecords(at id: StepID) -> [ProjectMapping.FullPictureRecord] {
    workspace.fetch(for: TensorHistoryNode.self).where(
      TensorHistoryNode.lineage == id.lineage && TensorHistoryNode.logicalTime == id.logicalTime
    ).first.map { Self.fullPictures(of: $0) } ?? []
  }

  /// Writes the full-size copies of a step's moodboard pictures, each by its digest unless the store
  /// has it, and returns their records (`pictures` by row); names it wrote are added to `written`.
  /// One that can't be written is left out: the step still has the smaller picture. So is one of
  /// `held` (by row too) the store doesn't have.
  private func placeFullPictures(
    _ pictures: [FullPicture.Stored?], held: [FullPicture.Stored?] = [], written: inout [String]
  ) -> [ProjectMapping.FullPictureRecord] {
    guard (pictures + held).contains(where: { $0 != nil }) else { return [] }
    var records: [ProjectMapping.FullPictureRecord] = []
    var added: [String] = []
    storeAccess.withLock { _ in
      _ = withWritableStore { store in
        for (index, picture) in pictures.prefix(ProjectMapping.FullPictureRecord.maximumCount).enumerated() {
          guard let picture else {
            if held.indices.contains(index), let other = held[index], Self.holds(store, other) {
              records.append(ProjectMapping.FullPictureRecord(index: index, picture: other.record))
            }
            continue
          }
          let record = ProjectMapping.FullPictureRecord(index: index, picture: picture.record)
          if Self.holds(store, picture) {
            records.append(record)
          } else if Self.write(picture, to: store) {
            records.append(record)
            added.append(record.tensorName)
          }
        }
      }
    }
    written += added
    return records
  }

  /// Writes back any of `pictures` the store no longer has, as `putBackSounds` does, while a step
  /// still names it: one let go with its last step stays gone.
  private func putBackFullPictures(_ pictures: [FullPicture.Stored]) {
    guard !pictures.isEmpty else { return }
    storeAccess.withLock { _ in
      _ = withWritableStore { store in
        let gone = pictures.filter { !Self.holds(store, $0) }
        guard !gone.isEmpty else { return }
        let named = Set(workspace.fetch(for: TensorHistoryNode.self).all().flatMap(Self.sharedBoardNames(of:)))
        for picture in gone where named.contains(ProjectMapping.FullPictureRecord.tensorName(picture.record)) {
          _ = Self.write(picture, to: store)
        }
      }
    }
  }

  /// Adds `pictures`, full-size copies by their moodboard rows, to the entry `key` finds: those still
  /// being made when it was written. Writes nothing when the entry isn't there.
  @concurrent func addFullPictures(_ pictures: [(index: Int, picture: FullPicture.Stored)], toEntry key: Int64) async {
    guard isOpen, let last = pictures.map(\.index).max(), last < ProjectMapping.FullPictureRecord.maximumCount,
          tree(items: false).step(tensorId: key) != nil
    else { return }
    var rows = [FullPicture.Stored?](repeating: nil, count: last + 1)
    for (index, picture) in pictures { rows[index] = picture }
    var written: [String] = []
    let records = placeFullPictures(rows, written: &written)
    guard !records.isEmpty else { return }
    await Self.interruption?(.placed)
    let workspace = workspace
    let succeeded = await withCheckedContinuation { continuation in
      workspace.performChanges([TensorHistoryNode.self, Layer.self, TensorMoodboardData.self]) { transaction in
        let rows = Rows(workspace)
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        guard let id = tree.step(tensorId: key), let node = rows.byID[id], var profile = ProjectMapping.Profile(node.profileData)
        else { return }
        let added = Set(records.map(\.index))
        profile.moodboardFull = (profile.moodboardFull ?? []).filter { !added.contains($0.index) } + records
        var builder = TensorHistoryNodeBuilder(from: node)
        builder.profileData = profile.bytes
        transaction.try(submit: TensorHistoryNodeChangeRequest.upsertRequest(builder.build()))
      } completionHandler: { continuation.resume(returning: $0) }
    }
    if succeeded { putBackFullPictures(pictures.map(\.picture)) }
    // Only what no step names goes: with the entry deleted, or the write failed, what was just written.
    removeTensors(written)
  }

  /// Where a test can run something else in the middle of a save or a delete (`interruption`).
  nonisolated enum Juncture: Sendable {
    /// A step's tensors are written or found in the store, and next the step naming them is written.
    case placed
    /// A step is deleted, and next the tensors only it used are removed.
    case deleted
  }

  /// Awaited at each `Juncture`, for tests.
  @TaskLocal static var interruption: (@Sendable (Juncture) async -> Void)?

  private static func holds(_ store: DynamicGraph.Store, _ picture: FullPicture.Stored) -> Bool {
    guard let shape = store.read(like: ProjectMapping.FullPictureRecord.tensorName(picture.record))?.shape else { return false }
    return shape.count == 1 && shape[0] == picture.png.count
  }

  /// Uncompressed: a PNG already is.
  private static func write(_ picture: FullPicture.Stored, to store: DynamicGraph.Store) -> Bool {
    var tensor = Tensor<UInt8>(.CPU, .C(picture.png.count))
    tensor.withUnsafeMutableBytes { _ = picture.png.copyBytes(to: $0) }
    let failure = Log.attempt(Log.history, "Saving a moodboard picture's full-size copy") {
      try store.write(ProjectMapping.FullPictureRecord.tensorName(picture.record), tensor: tensor, strict: true)
    }
    return failure == nil
  }

  /// Whether `bytes` hold `marker`'s UTF-8.
  private static func contains(_ bytes: [UInt8], _ marker: String) -> Bool {
    let marker = Array(marker.utf8)
    guard bytes.count >= marker.count else { return false }
    return (0...(bytes.count - marker.count)).contains { bytes[$0] == marker[0] && Array(bytes[$0..<($0 + marker.count)]) == marker }
  }

  /// The moodboard tensors a step names that steps share by content, each of which goes with the last
  /// step naming it: an entry's or an H3 Ref2VA run's `audio_<id>` (`placeMoodboardAudio`), and
  /// the full-size copies of its pictures (`placeFullPictures`).
  fileprivate static func sharedBoardNames(of node: TensorHistoryNode) -> [String] {
    let bytes = node.profileData
    guard ["moodboard_media", "ref2va_references", "moodboard_full"].contains(where: { contains(bytes, $0) }),
          let profile = ProjectMapping.Profile(bytes)
    else { return [] }
    return (profile.moodboardMedia ?? []).compactMap(\.audioTensorName) + (profile.ref2vaReferences ?? []).compactMap(\.audioTensorName)
      + (profile.moodboardFull ?? []).map(\.tensorName)
  }

  /// A run's references going into its step (`ProjectMapping.Ref2VAReferenceRecord`): a record as
  /// it is, or a moodboard audio file's sound, kept as an entry's is (`placeMoodboardAudio`).
  enum RunReference: @unchecked Sendable {
    case record(ProjectMapping.Ref2VAReferenceRecord)
    case audio(Tensor<Float>, sampleRate: Int, name: String)
  }

  /// `references`' records, each audio file's sound written (or shared) first; names written are
  /// added to `written`, with the sound by name, to put back if a delete takes it meanwhile.
  private func placeRunReferences(
    _ references: [RunReference], written: inout [String]
  ) throws -> (records: [ProjectMapping.Ref2VAReferenceRecord], sounds: [String: Tensor<Float>]) {
    let media = references.enumerated().compactMap { index, reference -> EntryMedia? in
      if case .audio(let samples, let rate, let name) = reference { return .audio(samples, sampleRate: rate, name: name, index: index) }
      return nil
    }
    let placed = try placeMoodboardAudio(media, sharing: true, written: &written)
    var byIndex: [Int: ProjectMapping.MoodboardMediaRecord] = [:]
    for record in placed.records { byIndex[record.index] = record }
    var sounds: [String: Tensor<Float>] = [:]
    let records = references.enumerated().map { index, reference -> ProjectMapping.Ref2VAReferenceRecord in
      switch reference {
      case .record(let record):
        return record
      case .audio(let samples, let rate, let name):
        guard let placed = byIndex[index], let id = placed.audioId else { return .leftOut(name: name) }
        sounds["audio_\(id)"] = samples
        return .audio(id: id, sampleRate: rate, name: name)
      }
    }
    return (records, sounds)
  }

  /// Writes back any of `sounds` (by tensor name) the store no longer has: a delete of the last
  /// other step naming one may have let it go between placing it and this step's commit.
  private func putBackSounds(_ sounds: [String: Tensor<Float>]) {
    guard !sounds.isEmpty else { return }
    storeAccess.withLock { _ in
      _ = withWritableStore { store in
        for (name, samples) in sounds where store.read(name, codec: [.fpzip, .zip]) == nil {
          store.write(name, tensor: samples, codec: [.fpzip, .zip])
        }
      }
    }
  }

  /// The longest sound an entry keeps (`MoodboardMediaRecord`): far past what H3 Ref2VA takes
  /// (15 s), so a file the run would refuse still comes back as it was, but bounding what a
  /// project file can make this read.
  static let maximumEntryAudioSeconds = 120.0

  /// An input entry's moodboard clips and audio files (`Profile.moodboardMedia`), in board order,
  /// each audio file's sound read from the store: nil when it's gone or isn't sound as an entry
  /// keeps it ([1 or 2 channels, samples], at most `maximumEntryAudioSeconds` at its rate).
  func moodboardMedia(at id: StepID) -> [(record: ProjectMapping.MoodboardMediaRecord, audio: Tensor<Float>?)] {
    moodboardMedia(of: moodboardRecords(at: id))
  }

  private func moodboardRecords(at id: StepID) -> [ProjectMapping.MoodboardMediaRecord] {
    workspace.fetch(for: TensorHistoryNode.self).where(
      TensorHistoryNode.lineage == id.lineage && TensorHistoryNode.logicalTime == id.logicalTime
    ).first.map { Self.moodboardMedia(of: $0) } ?? []
  }

  private func moodboardMedia(of records: [ProjectMapping.MoodboardMediaRecord])
    -> [(record: ProjectMapping.MoodboardMediaRecord, audio: Tensor<Float>?)]
  {
    records.map { record in
      guard let audioId = record.audioId, let rate = record.sampleRate, let samples = audio(id: audioId),
            samples.shape.count == 2, (1...2).contains(samples.shape[0]), samples.shape[1] > 0,
            Double(samples.shape[1]) <= Double(rate) * Self.maximumEntryAudioSeconds
      else { return (record, nil) }
      return (record, samples)
    }
  }

  private func append(
    frames tensors: OutputFrames, clip: ClipContent?, model: String, prompt: String,
    negativePrompt: String, seed: UInt32, settings: [String: JSONValue], createdAt: Date,
    duration: Double, timings: GenerationTimings?, reason: ProjectFormat.Reason, generated: Bool,
    moodboard: [MoodboardTensor], inputTensorId: Int64?,
    after parentTensorId: Int64?, refined: RefinedStep?, colorMatch: ColorMatch.Record?,
    edit editToSave: (record: Edit.Record, blobs: Edit.Blobs)?, depthMap: DepthMap.Record?, snapback: Snapback.Record? = nil,
    media: Media.Record? = nil,
    references: [RunReference] = [], agentJobID: String? = nil
  ) async throws -> HistoryItem {
    guard !tensors.isEmpty else { throw ProjectError.badImage }
    // Frames in a file are too many to hold even their thumbnails: those are written a batch at a
    // time before the step (`placeThumbnails`).
    var thumbnails = try Self.thumbnails(of: tensors, in: 0..<(tensors.isInFile ? 1 : tensors.count))
    let size = thumbnails[0].size
    if let composite = refined?.composite, refined?.layers != nil {
      // A layered step's thumbnail is its whole canvas, as Draw Things shows it.
      thumbnails[0] = (
        size, ImageTensor.jpeg(composite, quality: 0.75),
        ImageTensor.downsampled(composite).flatMap { ImageTensor.jpeg($0, quality: 0.5) })
    }
    var ids = NewIds(tensors: Set(storedTensorNames()), previews: Set(workspace.fetch(for: TensorHistoryNode.self).all().map(\.previewId)))
    // As addImage: moodboard tensors are "shuffle_<id>" with ids in their own band. A clip's
    // frames share them.
    let shuffleIds = moodboard.map { _ in ids.next(in: 1_600_000_000...1_799_999_999, prefix: "shuffle_") }
    // As in pushHistory: the preview id is the sum of the step's layer ids, plus each moodboard
    // image's id times its weight in thousandths.
    var moodboardPreview: Int64 = 0
    for (entry, shuffleId) in zip(moodboard, shuffleIds) {
      moodboardPreview &+= shuffleId &* Int64((entry.weight * 1000).rounded())
    }
    let tensorIds = (0..<tensors.count).map { _ in
      ids.next(in: 100_000_000...299_999_999, prefix: "tensor_history_", previewOffset: moodboardPreview)
    }
    // As addAudio: "audio_<id>" in the band above.
    let audioId = clip?.audio.map { _ in ids.next(in: 1_800_000_000...2_199_999_999, prefix: "audio_") }
    let inputAudioId = clip?.audioInput.map { _ in ids.next(in: 1_800_000_000...2_199_999_999, prefix: "audio_") }
    let layered = refined?.layers.flatMap { layeredRefine($0, frameTensorId: tensorIds[0]) }
    // The record as saved, naming its data's tensors.
    var edit: Edit.Record?
    var fullPictures: [ProjectMapping.FullPictureRecord] = []
    // H3 Ref2VA's references as saved, naming their sound's tensors.
    var runReferences: (records: [ProjectMapping.Ref2VAReferenceRecord], sounds: [String: Tensor<Float>])?
    var written: [String] = []
    do {
      // Named before they're written: a frame that can't be read or stored takes back the ones before it.
      written = tensorIds.map { "tensor_history_\($0)" } + shuffleIds.map { "shuffle_\($0)" }
      try writeFrames(tensors, names: tensorIds.map { "tensor_history_\($0)" })
      if !moodboard.isEmpty { try writeTensors(zip(moodboard, shuffleIds).map { ("shuffle_\($1)", $0.tensor) }) }
      if let audioId, let audio = clip?.audio {
        try writeTensor(audio, name: "audio_\(audioId)")
        written.append("audio_\(audioId)")
      }
      if let layered {
        for (name, tensor) in layered.images {
          try writeTensor(tensor, name: name)
          written.append(name)
        }
        for (name, mask) in layered.masks {
          try writeTensor(mask, name: name)
          written.append(name)
        }
      }
      if let inputAudioId, let audio = clip?.audioInput {
        try writeTensor(audio, name: "audio_\(inputAudioId)")
        written.append("audio_\(inputAudioId)")
      }
      if let editToSave {
        edit = try storeEditBlobs(editToSave.record, editToSave.blobs, written: &written)
      }
      if !references.isEmpty { runReferences = try placeRunReferences(references, written: &written) }
      fullPictures = placeFullPictures(moodboard.map(\.full), held: moodboard.map(\.held), written: &written)
    } catch {
      removeTensors(written)
      throw error
    }
    await Self.interruption?(.placed)

    var previewIds = tensorIds.map { $0 &+ moodboardPreview }
    if let layered {
      // Every layer's tensor and mask (`ImageHistoryManager.pushHistory`).
      previewIds[0] = layered.rows.reduce(moodboardPreview) { $0 &+ $1.tensorId &+ $1.maskId }
    }
    if tensors.isInFile {
      do {
        try await placeThumbnails(of: tensors, ids: previewIds)
      } catch {
        await removeThumbnails(previewIds)
        removeTensors(written)
        throw error
      }
    }
    let (width, height) = size
    let wallClock = Int64(createdAt.timeIntervalSince1970 * 1_000_000)

    let workspace = workspace
    // Read and written inside the transaction, so nothing else changes the tree in between.
    var appended: TensorHistoryNode?
    let succeeded = await withCheckedContinuation { continuation in
      workspace.performChanges([
        TensorHistoryNode.self, Layer.self, TensorMoodboardData.self, ThumbnailHistoryNode.self,
        ThumbnailHistoryHalfNode.self, Clip.self,
      ]) { transaction in
        let rows = Rows(workspace)
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        let parent = parentTensorId.flatMap(tree.step(tensorId:)) ?? tree.newest
        var changes = Changes()
        let first: StepID
        if let parent, let newest = tree.newest, parent != newest {
          changes.recordParents(tree, rows)
          first = changes.fork(from: parent, newest: newest, rows)
        } else {
          first = parent.map { StepID(lineage: $0.lineage, logicalTime: $0.logicalTime + 1) }
            ?? StepID(lineage: 0, logicalTime: 0)
        }
        changes.submit(rows, to: transaction)

        // As pushHistory: a new clip takes the next id.
        let clipId = clip.map { _ in
          (workspace.fetch(for: Clip.self).all(limit: .limit(1), orderBy: [Clip.clipId.descending])
            .first?.clipId ?? 0) + 1
        }
        for index in tensorIds.indices {
          let id = StepID(lineage: first.lineage, logicalTime: first.logicalTime + Int64(index))
          let step = ProjectMapping.Step(
            lineage: id.lineage, logicalTime: id.logicalTime, model: model, prompt: prompt,
            negativePrompt: negativePrompt, seed: seed, tensorId: tensorIds[index],
            previewId: previewIds[index], wallClock: wallClock + Int64(index),
            generationTime: duration, reason: reason, generated: generated,
            moodboardCount: moodboard.count,
            inputTensorId: index == 0 ? inputTensorId : nil,
            parentTensorId: index == 0
              ? parent.flatMap { tree.steps[$0]?.key } : tensorIds[index - 1],
            clipId: clipId, indexInAClip: index, hasAudio: audioId != nil,
            inputAudioId: inputAudioId, timings: index == 0 ? timings : nil,
            refine: index == 0 ? refined?.record : nil,
            colorMatch: index == 0 ? colorMatch : nil,
            edit: index == 0 ? edit : nil,
            depthMap: index == 0 ? depthMap : nil,
            snapback: index == 0 ? snapback : nil,
            fullPictures: index == 0 ? fullPictures : [],
            layerCount: index == 0 ? layered.map { Int32($0.rows.count) } : nil,
            contentOffset: index == 0 ? layered.map { ($0.rows.last!.x, $0.rows.last!.y) } : nil,
            canvasScale: index == 0 ? layered.map { $0.rows.last!.scaleFactorBy120 } : nil,
            media: index == 0 ? media : nil, ref2vaReferences: index == 0 ? runReferences?.records : nil,
            agentJobID: index == 0 ? agentJobID : nil)
          let node = ProjectMapping.node(for: step, settings: settings)
          if index == 0 { appended = node }
          transaction.try(submit: TensorHistoryNodeChangeRequest.upsertRequest(node))
          if index == 0, let layered {
            for (layerIndex, row) in layered.rows.enumerated() {
              transaction.try(
                submit: ProjectFormat.TensorDataChangeRequest.upsertRequest(
                  Layer(
                    lineage: id.lineage, logicalTime: id.logicalTime, index: Int64(layerIndex), x: row.x, y: row.y,
                    width: row.width, height: row.height, scaleFactorBy120: row.scaleFactorBy120, tensorId: row.tensorId,
                    maskId: row.maskId)))
            }
          } else {
            transaction.try(
              submit: ProjectFormat.TensorDataChangeRequest.upsertRequest(
                Layer(
                  lineage: id.lineage, logicalTime: id.logicalTime, index: 0, x: 0, y: 0,
                  width: width, height: height, scaleFactorBy120: 120, tensorId: tensorIds[index])))
          }
          for (moodIndex, (entry, shuffleId)) in zip(moodboard, shuffleIds).enumerated() {
            transaction.try(
              submit: TensorMoodboardDataChangeRequest.upsertRequest(
                TensorMoodboardData(
                  lineage: id.lineage, logicalTime: id.logicalTime, index: Int64(moodIndex),
                  shuffleId: shuffleId, weight: entry.weight)))
          }
          if !tensors.isInFile { Self.submit(thumbnails[index], id: previewIds[index], to: transaction) }
        }
        if let clip, let clipId {
          transaction.try(
            submit: ClipChangeRequest.upsertRequest(
              Clip(
                clipId: clipId, count: Int32(tensorIds.count), framesPerSecond: clip.framesPerSecond,
                width: width, height: height, audioId: audioId ?? 0)))
        }
      } completionHandler: { continuation.resume(returning: $0) }
    }
    guard succeeded, let node = appended else {
      if tensors.isInFile { await removeThumbnails(previewIds) }
      removeTensors(written)
      throw writeFailure
    }
    // A delete of the last other step using the same data can decide to remove it between the
    // check above and this step's commit: put back what's gone.
    if let edit, let editToSave { _ = try? storeEditBlobs(edit, editToSave.blobs, written: &written) }
    if let runReferences { putBackSounds(runReferences.sounds) }
    putBackFullPictures(moodboard.compactMap { $0.full ?? $0.held })
    // As pushHistory: the new step is the newest, which is where an open starts by default.
    setCurrentStep(nil)
    return HistoryItem(
      id: StepID(lineage: node.lineage, logicalTime: node.logicalTime), tensorId: tensorIds[0],
      previewId: previewIds[0], sidecar: Self.sidecar(for: node), inputTensorId: inputTensorId,
      moodboardCount: moodboard.count, weightedMoodboardCount: moodboard.count { $0.weight > 0 },
      clip: node.clipId >= 0
        ? ClipInfo(
          clipId: node.clipId, frames: tensorIds, framesPerSecond: clip?.framesPerSecond ?? 0,
          audioId: audioId, inputAudioId: inputAudioId, previewOffset: moodboardPreview)
        : media.map { .media($0, tensorId: tensorIds[0], previewOffset: previewIds[0] &- tensorIds[0]) })
  }

  /// Picks a save's random ids among those the project doesn't use: writing under a name the store
  /// has replaces what's there, and a failed save removes what it wrote.
  private struct NewIds {
    /// The names of the store's tensors, and the ids the steps' thumbnails are under, with those
    /// picked so far.
    var tensors: Set<String>
    var previews: Set<Int64>

    /// An id for the tensor `prefix` begins the name of; with `previewOffset`, its thumbnails are
    /// under the two's sum.
    mutating func next(in range: ClosedRange<Int64>, prefix: String, previewOffset: Int64? = nil) -> Int64 {
      while true {
        let id = Project.randomId(range)
        let preview = previewOffset.map { id &+ $0 }
        if tensors.contains(prefix + String(id)) || preview.map(previews.contains) == true { continue }
        tensors.insert(prefix + String(id))
        if let preview { previews.insert(preview) }
        return id
      }
    }
  }

  /// Where a saved run's ids come from, for tests to choose them.
  @TaskLocal static var randomId: @Sendable (ClosedRange<Int64>) -> Int64 = { Int64.random(in: $0) }

  private typealias Thumbnails = (size: (width: Int32, height: Int32), full: [UInt8]?, half: [UInt8]?)

  /// The thumbnails of `range`'s frames, a few frames at a time across the cores (a clip's frames
  /// together are large, so each image is dropped once its thumbnails are made).
  private static func thumbnails(of tensors: OutputFrames, in range: Range<Int>) throws -> [Thumbnails] {
    let made = Mutex([Thumbnails?](repeating: nil, count: range.count))
    DispatchQueue.concurrentPerform(iterations: range.count) { index in
      autoreleasepool {
        guard let image = (try? tensors.frame(range.lowerBound + index)).flatMap(ImageTensor.cgImage(from:)) else { return }
        let thumbnails = (
          size: (Int32(image.width), Int32(image.height)),
          full: ImageTensor.jpeg(image, quality: 0.75),
          half: ImageTensor.downsampled(image).flatMap { ImageTensor.jpeg($0, quality: 0.5) })
        made.withLock { $0[index] = thumbnails }
      }
    }
    let results = made.withLock { $0 }.compactMap(\.self)
    guard results.count == range.count else { throw ProjectError.badImage }
    return results
  }

  private static func submit(_ thumbnails: Thumbnails, id: Int64, to transaction: TransactionContext) {
    if let full = thumbnails.full {
      transaction.try(submit: ThumbnailHistoryNodeChangeRequest.upsertRequest(ThumbnailHistoryNode(id: id, data: full)))
    }
    if let half = thumbnails.half {
      transaction.try(submit: ThumbnailHistoryHalfNodeChangeRequest.upsertRequest(ThumbnailHistoryHalfNode(id: id, data: half)))
    }
  }

  /// Writes the frames' thumbnails under `ids`, which no step names yet, a batch to a transaction: a
  /// transaction holds everything in it until it ends.
  private func placeThumbnails(of tensors: OutputFrames, ids: [Int64]) async throws {
    let batch = 16
    for start in stride(from: 0, to: tensors.count, by: batch) {
      let range = start..<min(start + batch, tensors.count)
      let made = try Self.thumbnails(of: tensors, in: range)
      let succeeded = await withCheckedContinuation { continuation in
        workspace.performChanges([ThumbnailHistoryNode.self, ThumbnailHistoryHalfNode.self]) { transaction in
          for (index, thumbnails) in zip(range, made) { Self.submit(thumbnails, id: ids[index], to: transaction) }
        } completionHandler: { continuation.resume(returning: $0) }
      }
      guard succeeded else { throw writeFailure }
    }
  }

  /// Takes back what `placeThumbnails` wrote.
  private func removeThumbnails(_ ids: [Int64]) async {
    let workspace = workspace
    await withCheckedContinuation { continuation in
      workspace.performChanges([ThumbnailHistoryNode.self, ThumbnailHistoryHalfNode.self]) { transaction in
        for id in ids {
          if let thumbnail = workspace.fetch(for: ThumbnailHistoryNode.self).where(ThumbnailHistoryNode.id == id).first,
             let request = ThumbnailHistoryNodeChangeRequest.deletionRequest(thumbnail)
          {
            transaction.try(submit: request)
          }
          if let thumbnail = workspace.fetch(for: ThumbnailHistoryHalfNode.self).where(ThumbnailHistoryHalfNode.id == id).first,
             let request = ThumbnailHistoryHalfNodeChangeRequest.deletionRequest(thumbnail)
          {
            transaction.try(submit: request)
          }
        }
      } completionHandler: { _ in continuation.resume() }
    }
  }

  /// One layer row of a layered step (`TensorData`): x and y in canvas units (the source's
  /// pixels), width and height in the tensor's pixels, `scaleFactorBy120` its pixels per unit ×120.
  struct LayerRow {
    var tensorId: Int64
    var maskId: Int64
    var x: Int32
    var y: Int32
    var width: Int32
    var height: Int32
    var scaleFactorBy120: Int32 = 120
  }

  /// The layers of a merged refine (`RefinedStep.Layers`) and the tensors they need written: the
  /// source at the origin, reusing its step's tensor when that step is one plain layer of the same
  /// image there, carrying the paint mask (0xF9 painted, else its alpha's code, as Draw Things'
  /// brush and `ImageConverter.imageAndMask(from:)` write them); then the source step's own
  /// detail layers (`carriedDetail`); then the frame, `frameTensorId`, at its density, with a
  /// mask only where it isn't opaque.
  private func layeredRefine(_ layers: RefinedStep.Layers, frameTensorId: Int64) -> (
    rows: [LayerRow], images: [(String, Tensor<FloatType>)], masks: [(String, Tensor<UInt8>)]
  )? {
    let source = layers.source
    let width = source.width, height = source.height
    guard let alpha = CanvasMask.alpha(of: source, width: width, height: height),
          let frameAlpha = layers.frameAlpha ?? CanvasMask.alpha(of: layers.frame, width: layers.frame.width, height: layers.frame.height)
    else { return nil }
    var images: [(String, Tensor<FloatType>)] = []
    var masks: [(String, Tensor<UInt8>)] = []
    func newMaskId() -> Int64 { Int64.random(in: 300_000_000...599_999_999) }
    let opaque = !alpha.contains { $0 != 255 }
    var sourceTensorId: Int64
    if let id = layers.sourceTensorId, opaque, isPlainLayer(tensorId: id, width: width, height: height) {
      sourceTensorId = id
    } else {
      guard let tensor = ImageTensor.tensor(from: source) else { return nil }
      repeat {
        sourceTensorId = Int64.random(in: 100_000_000...299_999_999)
      } while sourceTensorId == frameTensorId
      images.append(("tensor_history_\(sourceTensorId)", tensor))
    }
    var sourceMaskId: Int64 = 0
    let paint = layers.paint
    let codes = alpha.indices.map { index -> UInt8 in
      paint.map { $0[index] != 0 } == true ? CanvasMask.Stored.painted : CanvasMask.Stored.code(alpha: alpha[index])
    }
    // Only a mask that says something: paint (under the frame) or transparency.
    if codes.contains(where: { $0 != CanvasMask.Stored.opaque }) {
      sourceMaskId = newMaskId()
      masks.append(("binary_mask_\(sourceMaskId)", Self.maskTensor(codes, width: width, height: height)))
    }
    var frameMaskId: Int64 = 0
    if frameAlpha.contains(where: { $0 != 255 }) {
      repeat { frameMaskId = newMaskId() } while frameMaskId == sourceMaskId
      masks.append((
        "binary_mask_\(frameMaskId)",
        Self.maskTensor(frameAlpha.map(CanvasMask.Stored.code(alpha:)), width: layers.frame.width, height: layers.frame.height)))
    }
    let frame = LayerRow(
      tensorId: frameTensorId, maskId: frameMaskId, x: layers.frameX, y: layers.frameY,
      width: Int32(layers.frame.width), height: Int32(layers.frame.height),
      scaleFactorBy120: layers.frameScaleFactorBy120)
    let carried = layers.sourceTensorId.map {
      carriedDetail(from: $0, under: frame, frameAlpha: frameAlpha, frameWidth: layers.frame.width)
    } ?? []
    return (
      [LayerRow(tensorId: sourceTensorId, maskId: sourceMaskId, x: 0, y: 0, width: Int32(width), height: Int32(height))]
        + carried + [frame],
      images, masks
    )
  }

  /// Most layers a merged refine keeps: the source, its carried detail, the frame.
  static let maxRefineLayers = 8

  /// The detail layers of the source's step (`detailLayers`'s: from its lowest layer finer than
  /// 120 up), carried into a refine of it so its detail outlives the next refine: the same
  /// tensors and masks (deleting a step only removes names no other step uses), moved by where
  /// the source's top left was on its canvas. One the new frame covers wholly and opaquely is
  /// dropped, whatever its density: it could never show again. Past `maxRefineLayers` the oldest go: the source layer
  /// below them already has them, at its own pixels (it's the step's image), so dropping one
  /// flattens it into the source.
  private func carriedDetail(from sourceTensorId: Int64, under frame: LayerRow, frameAlpha: [UInt8], frameWidth: Int) -> [LayerRow] {
    guard let layers = canvasLayers(imageTensorId: sourceTensorId),
          let start = layers.firstIndex(where: { $0.scaleFactorBy120 > 120 })
    else { return [] }
    let union = layers.dropFirst().reduce(Self.units(layers[0])) { $0.union(Self.units($1)) }
    let frameScale = Double(frame.scaleFactorBy120) / 120
    let frameUnits = CGRect(
      x: Double(frame.x), y: Double(frame.y), width: Double(frame.width) / frameScale,
      height: Double(frame.height) / frameScale)
    var carried: [LayerRow] = []
    for row in layers[start...] {
      let rect = Self.units(row).offsetBy(dx: -union.minX, dy: -union.minY)
      if frameUnits.contains(rect) {
        // Covered when every frame pixel over it is opaque.
        let x0 = Int(((rect.minX - frameUnits.minX) * frameScale).rounded(.down))
        let x1 = min(Int(((rect.maxX - frameUnits.minX) * frameScale).rounded(.up)), Int(frame.width))
        let y0 = Int(((rect.minY - frameUnits.minY) * frameScale).rounded(.down))
        let y1 = min(Int(((rect.maxY - frameUnits.minY) * frameScale).rounded(.up)), Int(frame.height))
        let opaque = (y0..<max(y1, y0)).allSatisfy { y in (x0..<max(x1, x0)).allSatisfy { frameAlpha[y * frameWidth + $0] == 255 } }
        if opaque { continue }
      }
      carried.append(
        LayerRow(
          tensorId: row.tensorId, maskId: row.maskId, x: row.x - Int32(union.minX), y: row.y - Int32(union.minY),
          width: row.width, height: row.height, scaleFactorBy120: row.scaleFactorBy120))
    }
    return Array(carried.suffix(Self.maxRefineLayers - 2))
  }

  /// Whether `tensorId` is some step's only layer, a plain image at the origin of this size.
  private func isPlainLayer(tensorId: Int64, width: Int, height: Int) -> Bool {
    let rows = workspace.fetch(for: Layer.self).where(Layer.tensorId == tensorId)
    return rows.contains { row in
      row.x == 0 && row.y == 0 && row.scaleFactorBy120 == 120 && row.maskId == 0 && row.width == width
        && row.height == height
        && workspace.fetch(for: Layer.self).where(Layer.lineage == row.lineage && Layer.logicalTime == row.logicalTime).count == 1
    }
  }

  static func maskTensor(_ codes: [UInt8], width: Int, height: Int) -> Tensor<UInt8> {
    var mask = Tensor<UInt8>(.CPU, .NC(height, width))
    mask.withUnsafeMutableBytes { raw in
      let bytes = raw.bindMemory(to: UInt8.self)
      for index in 0..<min(codes.count, bytes.count) { bytes[index] = codes[index] }
    }
    return mask
  }

  /// Deletes a step, its layers, thumbnails and tensors. Returns its parent's image tensor.
  @discardableResult
  @concurrent func delete(_ id: StepID) async throws -> Int64? {
    try await delete { _ in id }
  }

  /// Deletes every frame of a clip, as Draw Things deletes them one by one, last first; the last
  /// one takes the clip row and its soundtrack. Returns the first frame's parent's image tensor.
  ///
  /// A clip's frames are a run of step numbers on one lineage, which `deleteRun` deletes in one
  /// transaction, ending where the frame-by-frame deletes would; frame by frame, each delete
  /// reads and renumbers the whole project again, minutes for a clip in a project of many.
  /// Frames that aren't such a run are deleted frame by frame.
  @discardableResult
  @concurrent func deleteClip(frames: [Int64]) async throws -> Int64? {
    if let deleted = try await deleteRun(tensorIds: frames) { return deleted.parentTensorId }
    return try await deleteFrameByFrame(frames)
  }

  /// `deleteClip` as one `deleteHistory` per frame, last first: what `deleteRun` must match.
  @discardableResult
  @concurrent func deleteFrameByFrame(_ frames: [Int64]) async throws -> Int64? {
    var parent: Int64?
    for tensorId in frames.reversed() {
      parent = try await delete(tensorId: tensorId)
    }
    return parent
  }

  /// Deletes the steps whose images are `tensorIds`, when they're a run of step numbers on one
  /// lineage in that order, ending as `deleteHistory` on each of them, last first, would: one
  /// read, one renumbering (`Changes.shift(afterDeleting:on:)`) and one write. Their children
  /// outside the run record its first step's parent; thumbnails, clip rows and tensors go once
  /// nothing left uses them. Nil, changing nothing, when they aren't such a run, or when the
  /// frame-by-frame deletes could find other parents than the run does (`parentsHold`).
  func deleteRun(tensorIds: [Int64]) async throws -> DeletedRun? {
    let workspace = workspace
    var outcome: (tensorNames: [String], parentTensorId: Int64?)?
    let succeeded = await withCheckedContinuation { continuation in
      workspace.performChanges([
        TensorHistoryNode.self, Layer.self, TensorMoodboardData.self, ThumbnailHistoryNode.self,
        ThumbnailHistoryHalfNode.self, Clip.self,
      ]) { transaction in
        let rows = Rows(workspace)
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        // The steps the frame-by-frame deletes would find: deleting later steps never moves
        // earlier ones, so each image still names the step it names now.
        var run: [StepID] = []
        for tensorId in tensorIds {
          guard let id = tree.step(tensorId: tensorId), rows.byID[id] != nil,
                run.last.map({ id.lineage == $0.lineage && id.logicalTime == $0.logicalTime + 1 }) ?? true
          else { return }
          run.append(id)
        }
        guard let first = run.first, let last = run.last else { return }
        let deleted = Set(run)
        guard Self.parentsHold(deleting: run, images: tensorIds, tree, rows) else { return }
        let isDeleted = { (node: TensorHistoryNode) in
          deleted.contains(StepID(lineage: node.lineage, logicalTime: node.logicalTime))
        }

        // Each delete hands its children to its parent, so a child ends with the nearest
        // ancestor outside the run.
        func survivor(of id: StepID) -> StepID? {
          var seen: Set<StepID> = [id]
          var next = tree.steps[id]?.parent
          while let step = next, deleted.contains(step), seen.insert(step).inserted {
            next = tree.steps[step]?.parent
          }
          return next.flatMap { deleted.contains($0) ? nil : $0 }
        }
        let parentTensorId = survivor(of: first).flatMap { tree.steps[$0]?.key }
        var changes = Changes()
        changes.recordParents(tree, rows)
        for id in run {
          let tensorId = survivor(of: id).flatMap { tree.steps[$0]?.key } ?? 0
          for child in tree.children[id] ?? [] where !deleted.contains(child) {
            changes.setParent(of: child, to: tensorId, rows)
          }
        }
        // Deleted steps aren't written back (see `delete(_:)`).
        for id in run { changes.profiles[id] = nil }
        changes.shift(afterDeleting: first.logicalTime...last.logicalTime, on: first.lineage, rows)

        let isDeletedKey = { (lineage: Int64, logicalTime: Int64) in
          deleted.contains(StepID(lineage: lineage, logicalTime: logicalTime))
        }
        let nodes = rows.nodes.filter(isDeleted)
        let others = rows.nodes.filter { !isDeleted($0) }
        let layers = rows.layers.filter { isDeletedKey($0.lineage, $0.logicalTime) }
        let otherLayers = rows.layers.filter { !isDeletedKey($0.lineage, $0.logicalTime) }
        let moods = rows.moods.filter { isDeletedKey($0.lineage, $0.logicalTime) }
        let otherMoods = rows.moods.filter { !isDeletedKey($0.lineage, $0.logicalTime) }
        for node in nodes {
          if let request = TensorHistoryNodeChangeRequest.deletionRequest(node) {
            transaction.try(submit: request)
          }
        }
        for layer in layers {
          if let request = ProjectFormat.TensorDataChangeRequest.deletionRequest(layer) {
            transaction.try(submit: request)
          }
        }
        for mood in moods {
          if let request = TensorMoodboardDataChangeRequest.deletionRequest(mood) {
            transaction.try(submit: request)
          }
        }
        changes.submit(rows, to: transaction)

        // Thumbnails and tensors go once no step left uses them: a frame-by-frame delete keeps
        // what a frame still to go uses, and the last of them to go lets it go.
        let otherPreviews = Set(others.map(\.previewId))
        for previewId in Set(nodes.map(\.previewId)) where previewId != 0 && !otherPreviews.contains(previewId) {
          if let thumbnail = workspace.fetch(for: ThumbnailHistoryNode.self).where(
            ThumbnailHistoryNode.id == previewId
          ).first, let request = ThumbnailHistoryNodeChangeRequest.deletionRequest(thumbnail) {
            transaction.try(submit: request)
          }
          if let thumbnail = workspace.fetch(for: ThumbnailHistoryHalfNode.self).where(
            ThumbnailHistoryHalfNode.id == previewId
          ).first, let request = ThumbnailHistoryHalfNodeChangeRequest.deletionRequest(thumbnail) {
            transaction.try(submit: request)
          }
        }
        let used = Set(otherLayers.flatMap(Self.tensorNames(of:)))
          .union(others.compactMap { $0.tensorId > 0 ? "tensor_history_\($0.tensorId)" : nil })
          .union(otherMoods.map { "shuffle_\($0.shuffleId)" })
        var names = layers.flatMap(Self.tensorNames(of:)) + moods.map { "shuffle_\($0.shuffleId)" }
        names += nodes.compactMap { $0.tensorId > 0 ? "tensor_history_\($0.tensorId)" : nil }
        // As deleteHistory: a clip row and its soundtrack go with the clip's last frame.
        let goneClips = Set(nodes.map(\.clipId).filter { $0 >= 0 }).subtracting(others.map(\.clipId))
        if !goneClips.isEmpty {
          let clips = Array(workspace.fetch(for: Clip.self).all())
          let otherAudio = Set(clips.filter { !goneClips.contains($0.clipId) }.map(\.audioId))
          for clip in clips where goneClips.contains(clip.clipId) {
            if let request = ClipChangeRequest.deletionRequest(clip) { transaction.try(submit: request) }
            if clip.audioId > 0, !otherAudio.contains(clip.audioId) { names.append("audio_\(clip.audioId)") }
          }
        }
        // Reading every other step's settings for its audio input only when there's one to keep.
        let inputAudio = Set(nodes.compactMap { ProjectMapping.Profile($0.profileData)?.inputAudioId })
        if !inputAudio.isEmpty {
          let otherInputAudio = Set(others.compactMap { ProjectMapping.Profile($0.profileData)?.inputAudioId })
          names += inputAudio.subtracting(otherInputAudio).map { "audio_\($0)" }
        }
        // Moodboard audio and full-size pictures go with the last step naming them.
        let boardData = Set(nodes.flatMap(Self.sharedBoardNames(of:)))
        if !boardData.isEmpty {
          names += boardData.subtracting(others.flatMap(Self.sharedBoardNames(of:)))
        }
        // An edit's data goes with the last step naming it, as an input's audio does.
        let editData = Set(nodes.flatMap { ProjectMapping.Profile($0.profileData)?.edit?.tensorNames ?? [] })
        if !editData.isEmpty {
          names += editData.subtracting(others.flatMap { ProjectMapping.Profile($0.profileData)?.edit?.tensorNames ?? [] })
        }
        outcome = (Array(Set(names).subtracting(used)), parentTensorId)
      } completionHandler: { continuation.resume(returning: $0) }
    }
    guard succeeded else { throw writeFailure }
    guard let outcome else { return nil }
    await Self.interruption?(.deleted)
    removeTensors(outcome.tensorNames)
    return DeletedRun(parentTensorId: outcome.parentTensorId)
  }

  /// Whether deleting `run` frame by frame, each delete reading the tree afresh, finds the parents
  /// the run reads once. A tree finds a parent by position (Draw Things' rule, the step one earlier
  /// with the greatest lineage not above) or by the recorded tensor, preferring the rule's step
  /// when its layers hold that tensor (`ProjectTree.init`); positions change as each delete
  /// renumbers later steps, so a recorded tensor must name the same step wherever things sit:
  /// - Each frame's image is that one step's image and no other frame's layer, so a tensor
  ///   recorded for a frame names it by image. Other steps may hold it as a layer (a refine of
  ///   the frame keeps it as its source): a step recording it then finds such a holder instead
  ///   when the holder is the rule's step, which takes the step being numbered one past it, on its
  ///   lineage or above. The steps that record it before the frame's delete hands them on are its
  ///   children and those of the frames after it (each delete hands them down a frame) and any
  ///   step recording it already; for each, at every renumbering up to the frame's delete
  ///   (`shift(afterDeleting:on:)`'s counts, one delete at a time), none may sit one past a
  ///   holder on a lineage at or below its own. Then each finds the frame, as the run does, and
  ///   its delete hands it the frame's ancestor; after it, nothing records the image, which stays
  ///   in the store while a holder's layer uses it.
  /// - A frame's other layers (a refined canvas's source) hold tensors that are no frame's, and
  ///   that only that frame holds, or only it and its parent, whose image it is (a source reused
  ///   from the step refined). A step recording such a tensor finds the parent or, when the frame
  ///   is the rule's step, the frame, whose delete hands it the parent's image: what it recorded.
  /// - No step that renumbering can put right after a frame records a tensor that's no other
  ///   step's image: its parent is the rule's step alone. The rule's step is a frame only for a
  ///   step on the run's lineage or above, numbered one past a frame; steps only move down, never
  ///   off their lineage, so that takes a lineage at or above the run's and a number past its
  ///   start. Others (older history, lower branches) never have a frame as the rule's step.
  /// Anything else (a frame's image another step's image or another frame's layer, a step
  /// recording it that could sit right after a holder, a frame holding another frame's image or
  /// another step's image beyond its parent's, a step recording a lost image) falls back frame by
  /// frame.
  /// Steps recording nothing get their rule parent recorded first, as the first delete does.
  private static func parentsHold(deleting run: [StepID], images: [Int64], _ tree: ProjectTree, _ rows: Rows) -> Bool {
    let deleted = Set(run)
    let frameTensors = Set(images)
    var holders: [Int64: Set<StepID>] = [:]
    var held: [StepID: Set<Int64>] = [:]
    for layer in rows.layers where layer.tensorId > 0 {
      let id = StepID(lineage: layer.lineage, logicalTime: layer.logicalTime)
      holders[layer.tensorId, default: []].insert(id)
      if deleted.contains(id) { held[id, default: []].insert(layer.tensorId) }
    }
    var sharedImages: [(index: Int, image: Int64, holders: Set<StepID>)] = []
    for (index, (id, image)) in zip(run, images).enumerated() {
      guard tree.steps(tensorId: image) == [id] else { return false }
      let outside = (holders[image] ?? []).subtracting([id])
      guard outside.isDisjoint(with: deleted) else { return false }
      if !outside.isEmpty { sharedImages.append((index, image, outside)) }
      for tensorId in held[id] ?? [] where tensorId != image {
        guard !frameTensors.contains(tensorId) else { return false }
        let others = (holders[tensorId] ?? []).subtracting([id])
        guard others.isEmpty
          || (others.count == 1 && tree.steps(tensorId: tensorId) == Array(others)
            && tree.steps[id]?.parent == others.first)
        else { return false }
      }
    }
    guard let start = run.first, let end = run.last else { return false }
    if !sharedImages.isEmpty {
      // Where each step sits once the frames from `index` on are gone, as the deletes renumber.
      var greatest: [Int64: Int64] = [:]
      var lineagesAt: [Int64: Set<Int64>] = [:]
      for node in rows.nodes where (start.logicalTime...end.logicalTime).contains(node.logicalTime) {
        greatest[node.logicalTime] = max(greatest[node.logicalTime] ?? node.lineage, node.lineage)
        lineagesAt[node.logicalTime, default: []].insert(node.lineage)
      }
      func time(_ id: StepID, deletingFrom index: Int) -> Int64 {
        let from = start.logicalTime + Int64(index)
        guard id.lineage >= start.lineage, id.logicalTime > from, from <= end.logicalTime else { return id.logicalTime }
        var count: Int64 = 0
        for time in from...min(id.logicalTime - 1, end.logicalTime) {
          let maxAtTime = greatest[time] ?? start.lineage
          guard id.lineage < (maxAtTime > start.lineage ? maxAtTime : .max) else { continue }
          if id.lineage == start.lineage || lineagesAt[time]?.contains(id.lineage) != true { count += 1 }
        }
        return id.logicalTime - count
      }
      for shared in sharedImages {
        let handedDown = Set(run[shared.index...])
        let recorders = tree.steps.values.filter { step in
          !deleted.contains(step.id)
            && (step.recordedParent == shared.image || step.parent.map(handedDown.contains) == true)
        }
        for recorder in recorders {
          for holder in shared.holders where holder != recorder.id && recorder.id.lineage >= holder.lineage {
            let adjacent = ((shared.index + 1)...run.count).contains {
              time(recorder.id, deletingFrom: $0) == time(holder, deletingFrom: $0) + 1
            }
            if adjacent { return false }
          }
        }
      }
    }
    return !tree.steps.values.contains { step in
      guard !deleted.contains(step.id), step.id.lineage >= start.lineage, step.id.logicalTime > start.logicalTime,
            let recorded = step.recordedParent, recorded != 0
      else { return false }
      return tree.steps(tensorId: recorded).allSatisfy { $0 == step.id }
    }
  }

  /// What `deleteRun` deleted.
  nonisolated struct DeletedRun {
    var parentTensorId: Int64?
  }

  /// Deletes the step whose image is `tensorId`. Returns its parent's image tensor.
  @discardableResult
  @concurrent func delete(tensorId: Int64) async throws -> Int64? {
    try await delete { $0.step(tensorId: tensorId) }
  }

  /// Deletes a step as `ImageHistoryManager.deleteHistory` does: its layers and moodboard rows go,
  /// and later steps move down one step number on its lineage and on the higher lineages that
  /// have no step at its number (up to the greatest lineage there, when that's another step's).
  /// Its children record its parent as theirs.
  private func delete(_ target: @escaping @Sendable (ProjectTree) -> StepID?) async throws -> Int64? {
    let workspace = workspace
    var outcome: (tensorNames: [String], parentTensorId: Int64?)?
    let succeeded = await withCheckedContinuation { continuation in
      workspace.performChanges([
        TensorHistoryNode.self, Layer.self, TensorMoodboardData.self, ThumbnailHistoryNode.self,
        ThumbnailHistoryHalfNode.self, Clip.self,
      ]) { transaction in
        let rows = Rows(workspace)
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        guard let id = target(tree), let node = rows.byID[id] else { return }
        let parentTensorId = tree.steps[id]?.parent.flatMap { tree.steps[$0]?.key }
        var changes = Changes()
        changes.recordParents(tree, rows)
        for child in tree.children[id] ?? [] {
          changes.setParent(of: child, to: parentTensorId ?? 0, rows)
        }
        // Runs made from a deleted input entry record what's left of their input: the parent, when
        // it shows the same image, else the image itself (none for an empty canvas).
        if let step = tree.steps[id], step.isEntry, let key = step.key {
          let parentImage = step.parent.flatMap { tree.steps[$0]?.tensorId }
          let input = parentImage != nil && parentImage == step.tensorId ? parentTensorId : step.tensorId
          for child in tree.children[id] ?? [] {
            changes.setInput(of: child, from: key, to: input, rows)
          }
        }
        // The deleted step isn't written back. Recording its parent (a step Draw Things wrote,
        // with none recorded) would put it back, over whichever step moves into its key.
        changes.profiles[id] = nil
        changes.shift(afterDeleting: id, rows)

        let layers = rows.layers.filter { $0.lineage == id.lineage && $0.logicalTime == id.logicalTime }
        let moods = rows.moods.filter { $0.lineage == id.lineage && $0.logicalTime == id.logicalTime }
        if let request = TensorHistoryNodeChangeRequest.deletionRequest(node) {
          transaction.try(submit: request)
        }
        for layer in layers {
          if let request = ProjectFormat.TensorDataChangeRequest.deletionRequest(layer) {
            transaction.try(submit: request)
          }
        }
        for mood in moods {
          if let request = TensorMoodboardDataChangeRequest.deletionRequest(mood) {
            transaction.try(submit: request)
          }
        }
        changes.submit(rows, to: transaction)

        // Thumbnails and tensors go once no other step uses them.
        let others = rows.nodes.filter { $0.lineage != id.lineage || $0.logicalTime != id.logicalTime }
        if node.previewId != 0, !others.contains(where: { $0.previewId == node.previewId }) {
          if let thumbnail = workspace.fetch(for: ThumbnailHistoryNode.self).where(
            ThumbnailHistoryNode.id == node.previewId
          ).first, let request = ThumbnailHistoryNodeChangeRequest.deletionRequest(thumbnail) {
            transaction.try(submit: request)
          }
          if let thumbnail = workspace.fetch(for: ThumbnailHistoryHalfNode.self).where(
            ThumbnailHistoryHalfNode.id == node.previewId
          ).first, let request = ThumbnailHistoryHalfNodeChangeRequest.deletionRequest(thumbnail) {
            transaction.try(submit: request)
          }
        }
        let otherLayers = rows.layers.filter { !($0.lineage == id.lineage && $0.logicalTime == id.logicalTime) }
        let used = Set(otherLayers.flatMap(Self.tensorNames(of:)))
          .union(others.compactMap { $0.tensorId > 0 ? "tensor_history_\($0.tensorId)" : nil })
          .union(
            rows.moods.filter { !($0.lineage == id.lineage && $0.logicalTime == id.logicalTime) }
              .map { "shuffle_\($0.shuffleId)" })
        var names = layers.flatMap(Self.tensorNames(of:)) + moods.map { "shuffle_\($0.shuffleId)" }
        if node.tensorId > 0 { names.append("tensor_history_\(node.tensorId)") }
        // As deleteHistory: the clip row and its soundtrack go with the clip's last frame.
        if node.clipId >= 0, !others.contains(where: { $0.clipId == node.clipId }),
           let clip = workspace.fetch(for: Clip.self).where(Clip.clipId == node.clipId).first
        {
          if let request = ClipChangeRequest.deletionRequest(clip) { transaction.try(submit: request) }
          let otherClips = workspace.fetch(for: Clip.self).all().filter { $0.clipId != node.clipId }
          if clip.audioId > 0, !otherClips.contains(where: { $0.audioId == clip.audioId }) {
            names.append("audio_\(clip.audioId)")
          }
        }
        let profile = ProjectMapping.Profile(node.profileData)
        if let inputAudioId = profile?.inputAudioId,
           !others.contains(where: { ProjectMapping.Profile($0.profileData)?.inputAudioId == inputAudioId })
        {
          names.append("audio_\(inputAudioId)")
        }
        // Moodboard audio and full-size pictures go with the last step naming them.
        let boardData = Self.sharedBoardNames(of: node)
        if !boardData.isEmpty {
          let otherData = Set(others.flatMap(Self.sharedBoardNames(of:)))
          names += Set(boardData).filter { !otherData.contains($0) }
        }
        // An edit's data goes with the last step naming it, as an input's audio does.
        if let editData = profile?.edit?.tensorNames, !editData.isEmpty {
          let otherData = Set(others.flatMap { ProjectMapping.Profile($0.profileData)?.edit?.tensorNames ?? [] })
          names += editData.filter { !otherData.contains($0) }
        }
        outcome = (names.filter { !used.contains($0) }, parentTensorId)
      } completionHandler: { continuation.resume(returning: $0) }
    }
    guard succeeded else { throw writeFailure }
    guard let outcome else { return nil }
    await Self.interruption?(.deleted)
    removeTensors(outcome.tensorNames)
    return outcome.parentTensorId
  }

  /// For `--project-check`: drops every recorded parent, as in projects written before branching.
  @concurrent func forgetParentLinks() async {
    let workspace = workspace
    _ = await withCheckedContinuation { continuation in
      workspace.performChanges([TensorHistoryNode.self]) { transaction in
        for node in workspace.fetch(for: TensorHistoryNode.self).all() {
          guard var profile = ProjectMapping.Profile(node.profileData) else { continue }
          profile.parentTensorId = nil
          var builder = TensorHistoryNodeBuilder(from: node)
          builder.profileData = profile.bytes
          transaction.try(submit: TensorHistoryNodeChangeRequest.upsertRequest(builder.build()))
        }
      } completionHandler: { continuation.resume(returning: $0) }
    }
  }

  /// Every step, layer and moodboard row, read inside a transaction.
  private struct Rows {
    var nodes: [TensorHistoryNode]
    var byID: [StepID: TensorHistoryNode] = [:]
    var layers: [Layer]
    var moods: [TensorMoodboardData]

    init(_ workspace: SQLiteWorkspace) {
      nodes = Array(workspace.fetch(for: TensorHistoryNode.self).all())
      layers = Array(workspace.fetch(for: Layer.self).all())
      moods = Array(workspace.fetch(for: TensorMoodboardData.self).all())
      for node in nodes { byID[StepID(lineage: node.lineage, logicalTime: node.logicalTime)] = node }
    }
  }

  /// Edits to existing steps, written together: new keys for moved steps (their layers and
  /// moodboard rows move with them) and new parent links in `profile_data`.
  private struct Changes {
    var moved: [StepID: StepID] = [:]
    var profiles: [StepID: [UInt8]] = [:]

    /// Records each step's parent tensor where it isn't recorded yet, while Draw Things' rule
    /// still gives the parent.
    mutating func recordParents(_ tree: ProjectTree, _ rows: Rows) {
      for step in tree.steps.values where !step.recordsParent {
        if let parent = step.parent {
          if let tensorId = tree.steps[parent]?.key { setParent(of: step.id, to: tensorId, rows) }
        } else if step.id.logicalTime > 0 {
          setParent(of: step.id, to: 0, rows)
        }
      }
    }

    mutating func setParent(of id: StepID, to tensorId: Int64, _ rows: Rows) {
      guard var profile = profile(of: id, rows) else { return }
      profile.parentTensorId = tensorId
      profiles[id] = profile.bytes
    }

    /// Records `tensorId` as the step's input where it recorded `old`.
    mutating func setInput(of id: StepID, from old: Int64, to tensorId: Int64?, _ rows: Rows) {
      guard var profile = profile(of: id, rows), profile.inputTensorId == old else { return }
      profile.inputTensorId = tensorId
      profiles[id] = profile.bytes
    }

    /// The step's profile with the changes made so far.
    private func profile(of id: StepID, _ rows: Rows) -> ProjectMapping.Profile? {
      guard let node = rows.byID[id] else { return nil }
      return ProjectMapping.Profile(profiles[id] ?? node.profileData)
        ?? ProjectMapping.Profile(duration: node.generationTime, inputTensorId: nil, parentTensorId: nil)
    }

    /// pushHistory's fork from `parent` (not the newest step); returns the new step's key.
    mutating func fork(from parent: StepID, newest: StepID, _ rows: Rows) -> StepID {
      let maxLineage = newest.lineage
      // The greatest lineage at the parent's step number: Draw Things' "sacred" one there.
      if parent.logicalTime > 0,
         let sacred = rows.nodes.filter({ $0.logicalTime == parent.logicalTime }).map(\.lineage).max(),
         parent.lineage < sacred
      {
        for node in rows.nodes where node.lineage == parent.lineage {
          moved[StepID(lineage: node.lineage, logicalTime: node.logicalTime)] = StepID(
            lineage: node.logicalTime < parent.logicalTime ? maxLineage + 2 : maxLineage + 1,
            logicalTime: node.logicalTime)
        }
        return StepID(lineage: maxLineage + 2, logicalTime: parent.logicalTime + 1)
      }
      return StepID(lineage: maxLineage + 1, logicalTime: parent.logicalTime + 1)
    }

    /// deleteHistory's renumbering: which later steps move down one step number.
    mutating func shift(afterDeleting id: StepID, _ rows: Rows) {
      let time = id.logicalTime
      let maxAtTime = rows.nodes.filter { $0.logicalTime == time }.map(\.lineage).max() ?? id.lineage
      let upper = maxAtTime > id.lineage ? maxAtTime : .max
      let inRange = rows.nodes.filter {
        $0.logicalTime >= time && $0.lineage >= id.lineage && $0.lineage < upper
      }
      // Lineages with a step of their own at that number are other branches; they stay.
      let unrelated = Set(
        inRange.filter { $0.logicalTime == time && $0.lineage != id.lineage }.map(\.lineage))
      for node in inRange where node.logicalTime != time && !unrelated.contains(node.lineage) {
        moved[StepID(lineage: node.lineage, logicalTime: node.logicalTime)] = StepID(
          lineage: node.lineage, logicalTime: node.logicalTime - 1)
      }
    }

    /// `shift(afterDeleting:)` for each step numbered `run` on `lineage`, last first, at once.
    /// The delete at `t` judges lineages by the steps numbered `t`, which the deletes before it
    /// (all later numbers) never move: a lineage moves there when it's `lineage`, or below the
    /// greatest lineage at `t` (when that's above `lineage`) with no step of its own at `t`. A step
    /// numbered `s` past the run's start moves once for each such `t` before `s`: the earlier
    /// deletes leave it above `t` (and a step at `t` on another lineage keeps its own there).
    mutating func shift(afterDeleting run: ClosedRange<Int64>, on lineage: Int64, _ rows: Rows) {
      var greatest: [Int64: Int64] = [:]
      var lineagesAt: [Int64: Set<Int64>] = [:]
      for node in rows.nodes where run.contains(node.logicalTime) {
        greatest[node.logicalTime] = max(greatest[node.logicalTime] ?? node.lineage, node.lineage)
        lineagesAt[node.logicalTime, default: []].insert(node.lineage)
      }
      for node in rows.nodes where node.lineage >= lineage && node.logicalTime > run.lowerBound {
        // The run's own steps go.
        if node.lineage == lineage, run.contains(node.logicalTime) { continue }
        var count: Int64 = 0
        for time in run.lowerBound...min(node.logicalTime - 1, run.upperBound) {
          let maxAtTime = greatest[time] ?? lineage
          let upper = maxAtTime > lineage ? maxAtTime : .max
          guard node.lineage < upper else { continue }
          if node.lineage == lineage || lineagesAt[time]?.contains(node.lineage) != true { count += 1 }
        }
        if count > 0 {
          moved[StepID(lineage: node.lineage, logicalTime: node.logicalTime)] = StepID(
            lineage: node.lineage, logicalTime: node.logicalTime - count)
        }
      }
    }

    /// Old keys are deleted before anything is written, so a key freed by one move can take the
    /// next.
    func submit(_ rows: Rows, to transaction: TransactionContext) {
      let layers = rows.layers.filter { moved[StepID(lineage: $0.lineage, logicalTime: $0.logicalTime)] != nil }
      let moods = rows.moods.filter { moved[StepID(lineage: $0.lineage, logicalTime: $0.logicalTime)] != nil }
      for old in moved.keys {
        if let node = rows.byID[old], let request = TensorHistoryNodeChangeRequest.deletionRequest(node) {
          transaction.try(submit: request)
        }
      }
      for layer in layers {
        if let request = ProjectFormat.TensorDataChangeRequest.deletionRequest(layer) {
          transaction.try(submit: request)
        }
      }
      for mood in moods {
        if let request = TensorMoodboardDataChangeRequest.deletionRequest(mood) {
          transaction.try(submit: request)
        }
      }
      for old in Set(moved.keys).union(profiles.keys) {
        guard let node = rows.byID[old] else { continue }
        var builder = TensorHistoryNodeBuilder(from: node)
        if let new = moved[old] {
          builder.lineage = new.lineage
          builder.logicalTime = new.logicalTime
        }
        if let profile = profiles[old] { builder.profileData = profile }
        transaction.try(submit: TensorHistoryNodeChangeRequest.upsertRequest(builder.build()))
      }
      for layer in layers {
        guard let new = moved[StepID(lineage: layer.lineage, logicalTime: layer.logicalTime)] else { continue }
        var builder = ProjectFormat.TensorDataBuilder(from: layer)
        builder.lineage = new.lineage
        builder.logicalTime = new.logicalTime
        transaction.try(submit: ProjectFormat.TensorDataChangeRequest.upsertRequest(builder.build()))
      }
      for mood in moods {
        guard let new = moved[StepID(lineage: mood.lineage, logicalTime: mood.logicalTime)] else { continue }
        var builder = TensorMoodboardDataBuilder(from: mood)
        builder.lineage = new.lineage
        builder.logicalTime = new.logicalTime
        transaction.try(submit: TensorMoodboardDataChangeRequest.upsertRequest(builder.build()))
      }
    }
  }

  #if DEBUG
  /// For tests: adds a layer of image `tensorId` at index `index` to the step whose image is
  /// `imageOf`, as a refined canvas's source or as Draw Things projects share tensors, with a new
  /// mask `maskId`; `writing` writes a new tensor for it.
  @concurrent func addLayerForTests(
    tensorId: Int64, index: Int64, toStepOf imageOf: Int64, maskId: Int64 = 0, writing: Bool = false
  ) async throws {
    if writing { try writeTensor(Tensor<FloatType>(.CPU, .NHWC(1, 8, 8, 3)), name: "tensor_history_\(tensorId)") }
    if maskId > 0 {
      let codes = [UInt8](repeating: CanvasMask.Stored.painted, count: 64)
      try writeTensor(Self.maskTensor(codes, width: 8, height: 8), name: "binary_mask_\(maskId)")
    }
    let workspace = workspace
    _ = await withCheckedContinuation { continuation in
      workspace.performChanges([TensorHistoryNode.self, Layer.self]) { transaction in
        let tree = ProjectTree(
          nodes: Array(workspace.fetch(for: TensorHistoryNode.self).all()),
          layers: Array(workspace.fetch(for: Layer.self).all()), items: false)
        guard let id = tree.step(tensorId: imageOf),
              let layer = workspace.fetch(for: Layer.self).where(
                Layer.lineage == id.lineage && Layer.logicalTime == id.logicalTime
              ).first
        else { return }
        var builder = ProjectFormat.TensorDataBuilder(from: layer)
        builder.index = index
        builder.tensorId = tensorId
        builder.maskId = maskId
        transaction.try(submit: ProjectFormat.TensorDataChangeRequest.upsertRequest(builder.build()))
      } completionHandler: { continuation.resume(returning: $0) }
    }
  }

  /// For tests: makes `tensorId` the image of the step whose image is `imageOf` through the node's
  /// own field, as Draw Things steps without layers keep it, so two steps share one image.
  @concurrent func setNodeImageForTests(tensorId: Int64, ofStepOf imageOf: Int64) async {
    let workspace = workspace
    _ = await withCheckedContinuation { continuation in
      workspace.performChanges([TensorHistoryNode.self, Layer.self, TensorMoodboardData.self]) { transaction in
        let rows = Rows(workspace)
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        guard let id = tree.step(tensorId: imageOf), let node = rows.byID[id] else { return }
        var builder = TensorHistoryNodeBuilder(from: node)
        builder.dataStored = 0
        builder.tensorId = tensorId
        transaction.try(submit: TensorHistoryNodeChangeRequest.upsertRequest(builder.build()))
      } completionHandler: { continuation.resume(returning: $0) }
    }
  }

  /// For tests: records `parentTensorId` as the parent of the step whose image is `imageOf`.
  @concurrent func setRecordedParentForTests(_ parentTensorId: Int64, ofStepOf imageOf: Int64) async {
    let workspace = workspace
    _ = await withCheckedContinuation { continuation in
      workspace.performChanges([TensorHistoryNode.self, Layer.self, TensorMoodboardData.self]) { transaction in
        let rows = Rows(workspace)
        let tree = ProjectTree(nodes: rows.nodes, layers: rows.layers, items: false)
        guard let id = tree.step(tensorId: imageOf), let node = rows.byID[id],
              var profile = ProjectMapping.Profile(node.profileData)
        else { return }
        profile.parentTensorId = parentTensorId
        var builder = TensorHistoryNodeBuilder(from: node)
        builder.profileData = profile.bytes
        transaction.try(submit: TensorHistoryNodeChangeRequest.upsertRequest(builder.build()))
      } completionHandler: { continuation.resume(returning: $0) }
    }
  }

  /// For tests: every row a delete changes, in key order, and the tensor store's names.
  nonisolated struct Contents: Equatable {
    var nodes: [TensorHistoryNode]
    var layers: [ProjectFormat.TensorData]
    var moods: [TensorMoodboardData]
    var clips: [Clip]
    var thumbnails: [Int64]
    var halfThumbnails: [Int64]
    var tensorNames: [String]
  }

  func contents() -> Contents {
    let key = { (lineage: Int64, logicalTime: Int64) in [lineage, logicalTime] }
    let tensorNames = storedTensorNames()
    return workspace.fetchWithinASnapshot {
      Contents(
        // JSONEncoder orders keys as it likes, so profiles are compared with their keys sorted.
        nodes: workspace.fetch(for: TensorHistoryNode.self).all().map { node in
          guard let object = try? JSONSerialization.jsonObject(with: Data(node.profileData)),
                let sorted = try? JSONSerialization.data(withJSONObject: object, options: .sortedKeys)
          else { return node }
          var builder = TensorHistoryNodeBuilder(from: node)
          builder.profileData = [UInt8](sorted)
          return builder.build()
        }
        .sorted { key($0.lineage, $0.logicalTime).lexicographicallyPrecedes(key($1.lineage, $1.logicalTime)) },
        layers: workspace.fetch(for: Layer.self).all()
          .sorted { (key($0.lineage, $0.logicalTime) + [$0.index]).lexicographicallyPrecedes(key($1.lineage, $1.logicalTime) + [$1.index]) },
        moods: workspace.fetch(for: TensorMoodboardData.self).all()
          .sorted { (key($0.lineage, $0.logicalTime) + [$0.index]).lexicographicallyPrecedes(key($1.lineage, $1.logicalTime) + [$1.index]) },
        clips: workspace.fetch(for: Clip.self).all().sorted { $0.clipId < $1.clipId },
        thumbnails: workspace.fetch(for: ThumbnailHistoryNode.self).all().map(\.id).sorted(),
        halfThumbnails: workspace.fetch(for: ThumbnailHistoryHalfNode.self).all().map(\.id).sorted(),
        tensorNames: tensorNames)
    }
  }

  #endif

  private static func tensorNames(of layer: Layer) -> [String] {
    [
      ("tensor_history", layer.tensorId), ("binary_mask", layer.maskId),
      ("depth_map", layer.depthMapId), ("scribble", layer.scribbleId), ("pose", layer.poseId),
      ("color_palette", layer.colorPaletteId), ("custom", layer.customId),
    ].compactMap { $0.1 > 0 ? "\($0.0)_\($0.1)" : nil }
  }

  // MARK: - Edit data

  /// Every tensor's name in the store, sorted; empty when it won't open. Read-only.
  func storedTensorNames() -> [String] {
    storeAccess.withLock { _ in
      var names: [String] = []
      _ = graph.openStore(url.path, flags: [.readOnly]) { names = $0.keys }
      return names.sorted()
    }
  }

  /// Writes an Edit step's large data (`Edit.Blobs`) into the store as the record names it, and
  /// returns the record with each one's tensor id; names it newly wrote are added to `written`.
  /// Data already in the store under its digest is shared rather than written again: an id
  /// starts from the digest (`Edit.blobId(forDigest:)`) and moves up past a tensor holding other
  /// data. A record that already has its ids keeps them, its data written back where it's gone.
  /// Throws when the data isn't what the record's digests say.
  private func storeEditBlobs(_ record: Edit.Record, _ blobs: Edit.Blobs, written: inout [String]) throws -> Edit.Record {
    var record = record
    var noiseTensor: Tensor<UInt8>?
    var histogramTensor: Tensor<Float64>?
    var lutTensor: Tensor<Float16>?
    var healTensor: Tensor<UInt8>?
    if let ref = record.realNoise {
      guard let noise = blobs.realNoise, noise.digest == ref.digest, let tensor = Self.noiseTensor(noise) else {
        throw ProjectError.missingEditData
      }
      noiseTensor = tensor
    }
    if let ref = record.referenceHistogram {
      guard let table = blobs.referenceHistogram, table.digest == ref.digest, let tensor = Self.histogramTensor(table) else {
        throw ProjectError.missingEditData
      }
      histogramTensor = tensor
    }
    if let ref = record.lut {
      guard let table = blobs.lut, table.digest == ref.digest, let tensor = Self.lutTensor(table) else {
        throw ProjectError.missingEditData
      }
      lutTensor = tensor
    }
    if let ref = record.heal {
      guard let strokes = blobs.heal, strokes.digest == ref.digest, let tensor = Self.healTensor(strokes) else {
        throw ProjectError.missingEditData
      }
      healTensor = tensor
    }
    let (placed, added, failed): (Edit.Record, [String], Bool) = storeAccess.withLock { _ in
      var placed = record
      var added: [String] = []
      let opened = withWritableStore { store in
        /// The id for data of `digest`: the recorded one, or the first in the band from the
        /// digest whose tensor is missing or holds the same data; written when missing.
        func place(_ prefix: String, _ digest: String, _ recorded: Int64?, _ stored: (AnyTensor) -> String?, _ write: (String) -> Void)
          -> Int64
        {
          var id = recorded ?? Edit.blobId(forDigest: digest)
          while true {
            let name = "\(prefix)\(id)"
            guard let existing = store.read(name, codec: [.fpzip, .zip]) else {
              write(name)
              added.append(name)
              return id
            }
            if recorded != nil || stored(existing) == digest { return id }
            id = id == Edit.blobIds.upperBound ? Edit.blobIds.lowerBound : id + 1
          }
        }
        if let ref = record.realNoise, let tensor = noiseTensor {
          placed.realNoise?.id = place(
            Edit.StoredNoise.prefix, ref.digest, ref.id, { Self.realNoise(from: $0, ref)?.digest },
            { store.write($0, tensor: tensor, codec: [.fpzip, .zip]) })
        }
        if let ref = record.referenceHistogram, let tensor = histogramTensor {
          placed.referenceHistogram?.id = place(
            Edit.StoredHistogram.prefix, ref.digest, ref.id, { Self.histogram(from: $0)?.digest },
            { store.write($0, tensor: tensor, codec: [.fpzip, .zip]) })
        }
        if let ref = record.lut, let tensor = lutTensor {
          placed.lut?.id = place(
            Edit.StoredLUT.prefix, ref.digest, ref.id, { Self.lut(from: $0, ref)?.digest },
            { store.write($0, tensor: tensor, codec: [.fpzip, .zip]) })
        }
        if let ref = record.heal, let tensor = healTensor {
          // Bytes, not numbers: zip alone (fpzip is for floating point).
          placed.heal?.id = place(
            Edit.StoredHeal.prefix, ref.digest, ref.id, { Self.heal(from: $0)?.digest }, { store.write($0, tensor: tensor, codec: [.zip]) })
        }
      }
      if !opened { return (record, added, true) }
      return (placed, added, false)
    }
    written += added
    if failed { throw writeFailure }
    record = placed
    return record
  }

  /// What an Edit step renders with: its record's measurements and the data it names, read from
  /// the store and checked against the record's digests. Throws `ProjectError.missingEditData`
  /// when any of it is gone or different; `editData(for:)` says which.
  func editContext(for record: Edit.Record) throws -> EditPipeline.Context {
    let loaded = editData(for: record)
    guard loaded.missing.isEmpty else { throw ProjectError.missingEditData }
    return record.context(with: loaded.blobs)
  }

  /// The data an Edit step's record names, each read on its own: what's there and matches its
  /// digest, and which are gone or different, so opening the step turns off only the settings
  /// whose data is lost (`Edit.Record.options(without:)`). A store that won't open is missing all.
  func editData(for record: Edit.Record) -> Edit.LoadedData {
    var named = Edit.MissingData()
    if record.realNoise != nil { named.insert(.realNoise) }
    if record.referenceHistogram != nil { named.insert(.referenceHistogram) }
    if record.lut != nil { named.insert(.lut) }
    if record.heal != nil { named.insert(.heal) }
    guard !named.isEmpty else { return Edit.LoadedData(blobs: Edit.Blobs(), missing: []) }
    return storeAccess.withLock { _ in
      var loaded = Edit.LoadedData(blobs: Edit.Blobs(), missing: named)
      graph.openStore(url.path, flags: [.readOnly]) { store in
        func read(_ name: String?) -> AnyTensor? { name.flatMap { store.read($0, codec: [.fpzip, .zip]) } }
        if let ref = record.realNoise, let noise = read(ref.tensorName).flatMap({ Self.realNoise(from: $0, ref) }), noise.digest == ref.digest {
          loaded.blobs.realNoise = noise
          loaded.missing.remove(.realNoise)
        }
        if let ref = record.referenceHistogram, let table = read(ref.tensorName).flatMap(Self.histogram(from:)), table.digest == ref.digest {
          loaded.blobs.referenceHistogram = table
          loaded.missing.remove(.referenceHistogram)
        }
        if let ref = record.lut, let table = read(ref.tensorName).flatMap({ Self.lut(from: $0, ref) }), table.digest == ref.digest {
          loaded.blobs.lut = table
          loaded.missing.remove(.lut)
        }
        if let ref = record.heal, let strokes = read(ref.tensorName).flatMap(Self.heal(from:)), strokes.digest == ref.digest {
          loaded.blobs.heal = strokes
          loaded.missing.remove(.heal)
        }
      }
      return loaded
    }
  }

  /// grain.py's patch bytes as a `[count, patch, patch, 3]` tensor.
  private static func noiseTensor(_ noise: GrainProfile.RealNoise) -> Tensor<UInt8>? {
    let length = noise.count * noise.patch * noise.patch * 3
    guard noise.count > 0, noise.patch > 0, noise.data.count == length else { return nil }
    var tensor = Tensor<UInt8>(.CPU, .NHWC(noise.count, noise.patch, noise.patch, 3))
    tensor.withUnsafeMutableBytes { target in noise.data.withUnsafeBytes { target.copyMemory(from: $0) } }
    return tensor
  }

  private static func realNoise(from stored: AnyTensor, _ ref: Edit.StoredNoise) -> GrainProfile.RealNoise? {
    let tensor = Tensor<UInt8>(stored)
    guard tensor.shape.count == 4, tensor.shape[0] == ref.count, tensor.shape[1] == ref.patch else { return nil }
    let length = ref.count * ref.patch * ref.patch * 3
    let data = tensor.withUnsafeBytes { Data($0.prefix(length)) }
    guard data.count == length else { return nil }
    return GrainProfile.RealNoise(patch: ref.patch, count: ref.count, enc: ref.enc, curve: ref.curve, data: data)
  }

  /// Luma, red, green and blue as a `[4, levels]` tensor.
  private static func histogramTensor(_ table: Edit.HistogramTable) -> Tensor<Float64>? {
    let rows = [table.luma, table.red, table.green, table.blue]
    let levels = table.luma.count
    guard levels > 0, rows.allSatisfy({ $0.count == levels }) else { return nil }
    var tensor = Tensor<Float64>(.CPU, .NC(4, levels))
    for (row, values) in rows.enumerated() {
      for (level, value) in values.enumerated() { tensor[row, level] = value }
    }
    return tensor
  }

  private static func histogram(from stored: AnyTensor) -> Edit.HistogramTable? {
    let tensor = Tensor<Float64>(stored)
    guard tensor.shape.count == 2, tensor.shape[0] == 4 else { return nil }
    let levels = tensor.shape[1]
    let rows = (0..<4).map { row in (0..<levels).map { tensor[row, $0] } }
    return Edit.HistogramTable(luma: rows[0], red: rows[1], green: rows[2], blue: rows[3])
  }

  /// A LUT's Float16 entries as a `[size, size, size, 3]` tensor, in `LUTTable.data`'s order.
  private static func lutTensor(_ table: Edit.LUTTable) -> Tensor<Float16>? {
    let size = table.size
    guard size > 0, table.data.count == size * size * size * 3 * 2 else { return nil }
    var tensor = Tensor<Float16>(.CPU, .NHWC(size, size, size, 3))
    tensor.withUnsafeMutableBytes { target in table.data.withUnsafeBytes { target.copyMemory(from: $0) } }
    return tensor
  }

  private static func lut(from stored: AnyTensor, _ ref: Edit.StoredLUT) -> Edit.LUTTable? {
    let tensor = Tensor<Float16>(stored)
    let size = ref.size
    guard tensor.shape.count == 4, tensor.shape[0] == size, tensor.shape[3] == 3 else { return nil }
    let length = size * size * size * 3 * 2
    let data = tensor.withUnsafeBytes { Data($0.prefix(length)) }
    guard data.count == length else { return nil }
    var table = Edit.LUTTable(name: ref.name, size: size, values: [], domainMin: ref.domainMin, domainMax: ref.domainMax)
    table.data = data
    return table
  }

  /// Heal strokes' encoding (`Edit.HealStrokes.encoded`) as a `[bytes]` UInt8 tensor.
  private static func healTensor(_ strokes: Edit.HealStrokes) -> Tensor<UInt8>? {
    let bytes = strokes.encoded
    guard !bytes.isEmpty else { return nil }
    var tensor = Tensor<UInt8>(.CPU, .C(bytes.count))
    tensor.withUnsafeMutableBytes { target in bytes.withUnsafeBytes { target.copyMemory(from: $0) } }
    return tensor
  }

  /// The strokes a `[bytes]` tensor holds; nil for any other shape, or bytes that don't decode
  /// (another version, or damaged: `HealStrokes(encoded:)` checks every value).
  private static func heal(from stored: AnyTensor) -> Edit.HealStrokes? {
    let tensor = Tensor<UInt8>(stored)
    guard tensor.shape.count == 1, tensor.shape[0] > 0 else { return nil }
    let data = tensor.withUnsafeBytes { Data($0.prefix(tensor.shape[0])) }
    return Edit.HealStrokes(encoded: data)
  }

  private func writeTensor<Element: TensorNumeric>(_ tensor: Tensor<Element>, name: String) throws {
    try writeTensors([(name, tensor)])
  }

  /// Writes the tensors in one opening of the store.
  private func writeTensors<Element: TensorNumeric>(_ tensors: [(name: String, tensor: Tensor<Element>)])
    throws
  {
    let written = storeAccess.withLock { _ in
      withWritableStore { store in
        for (name, tensor) in tensors { store.write(name, tensor: tensor, codec: [.fpzip, .zip]) }
      }
    }
    if !written { throw writeFailure }
  }

  /// Writes a run's frames. Those in a file, which can take many minutes, are read outside
  /// `storeAccess` and written one opening of the store each, so what else needs the store gets its
  /// turn in between.
  private func writeFrames(_ frames: OutputFrames, names: [String]) throws {
    func write(_ tensors: [(name: String, tensor: Tensor<FloatType>)]) throws {
      var failure: Error?
      let opened = storeAccess.withLock { _ in
        withWritableStore { store in
          do {
            for (name, tensor) in tensors { try store.write(name, tensor: tensor, strict: true, codec: [.fpzip, .zip]) }
          } catch {
            failure = error
          }
        }
      }
      if let failure { throw failure }
      if !opened { throw writeFailure }
    }
    guard frames.isInFile else { return try write(names.enumerated().map { ($1, try frames.frame($0)) }) }
    for (index, name) in names.enumerated() {
      try autoreleasepool { try write([(name, frames.frame(index))]) }
    }
  }

  /// Removes tensors, but never a moodboard sound (`MoodboardMediaRecord.audioIds`) or full-size
  /// picture a committed step names now: a delete decides to let one go in its transaction, and a
  /// run or entry saved after it may share that very one before the delete gets here (`removable`).
  private func removeTensors(_ names: [String]) {
    guard !names.isEmpty else { return }
    storeAccess.withLock { _ in
      var removing = names
      if names.contains(where: Self.isSharedBoardName) {
        let named = Set(workspace.fetch(for: TensorHistoryNode.self).all().flatMap(Self.sharedBoardNames(of:)))
        removing = Self.removable(names, named: named)
      }
      _ = withWritableStore { store in
        for name in removing { store.remove(name) }
      }
    }
  }

  /// Whether `name` is a moodboard sound's tensor (`audio_<id>`, the id in
  /// `MoodboardMediaRecord.audioIds`), which entries and runs share.
  nonisolated static func isBoardAudioName(_ name: String) -> Bool {
    guard name.hasPrefix("audio_"), let id = Int64(name.dropFirst("audio_".count)) else { return false }
    return ProjectMapping.MoodboardMediaRecord.audioIds.contains(id)
  }

  /// Whether `name` is a tensor steps share by content (`sharedBoardNames`): a moodboard sound's or
  /// full-size picture's.
  nonisolated static func isSharedBoardName(_ name: String) -> Bool {
    let prefix = ProjectMapping.FullPictureRecord.tensorPrefix
    return isBoardAudioName(name) || name.hasPrefix(prefix) && FullPicture.isDigest(name.dropFirst(prefix.count))
  }

  /// `names` without the moodboard sounds and full-size pictures in `named` (what committed steps
  /// name when they're removed): any other tensor goes as asked.
  nonisolated static func removable(_ names: [String], named: Set<String>) -> [String] {
    names.filter { !(isSharedBoardName($0) && named.contains($0)) }
  }

  /// Opens the tensor store by path to write, the caller holding `storeAccess`: only while the
  /// project is open and its file is there. The store opens the path whatever is there, so a
  /// write after a delete moved the file (an import or a job that was mid-save, or tidying up
  /// after a failed save, `removeTensors`) would make a new, empty project file at the old path.
  /// `close` waits on the same lock, so a write that passed the check is done before files move.
  /// False when it didn't open.
  private func withWritableStore(_ body: (DynamicGraph.Store) -> Void) -> Bool {
    guard isOpen, FileManager.default.fileExists(atPath: url.path) else { return false }
    // Default flags would truncate the file on close; Draw Things opens it with none.
    let result = graph.openStore(url.path, flags: []) { body($0) }
    if case .failure = result { return false }
    return true
  }

  /// A failed write's error: `closed` when the project closed meanwhile (a delete, a rename), which
  /// is why it failed, rather than a write that couldn't be made.
  private var writeFailure: ProjectError { isOpen ? .writeFailed : .closed }
}

/// A project's steps and how they connect. A step's parent is the step whose image it recorded
/// as `parent_tensor_id`, when there is one; otherwise Draw Things' rule: the step one number
/// earlier with the greatest lineage not above its own.
///
/// A step's image is its top canvas layer. Draw Things places a generation over part of a larger
/// canvas as a new layer, so the layers below repeat the earlier image on every step that builds
/// on it.
nonisolated struct ProjectTree: Sendable {
  struct Step {
    var id: StepID
    /// The image layer's tensor.
    var tensorId: Int64?
    var parent: StepID?
    var generated: Bool
    var wallClock: Int64
    /// Whether `profile_data` records the parent (`parent_tensor_id`).
    var recordsParent: Bool
    /// The parent tensor `profile_data` records (0: none).
    var recordedParent: Int64?
    /// An input entry's own key (`ProjectMapping.Profile.entryKey`): it's found and recorded as a
    /// parent by it, since its image, if any, is the canvas's, listed by the canvas's own step.
    var entryKey: Int64?
    /// Draw Things' reason for the step (`tensor_history.fbs` `Reason`), by its raw value.
    var reasonValue: Int32 = ProjectFormat.Reason.generate.rawValue
    /// Written as an input entry (`ProjectMapping.Profile.inputEntry`).
    var isEntry = false

    /// What finds this step and what its children record as their parent: the entry key, else the
    /// image.
    var key: Int64? { entryKey ?? tensorId }
  }

  private(set) var steps: [StepID: Step] = [:]
  /// The generated steps, as History lists them.
  private(set) var items: [StepID: HistoryItem] = [:]
  /// Each step's children, newest first.
  private(set) var children: [StepID: [StepID]] = [:]
  /// The step with the greatest lineage and, on it, the greatest step number: the one Draw Things
  /// opens on and appends after.
  private(set) var newest: StepID?
  /// The steps whose image is each tensor, input entries showing another step's image aside
  /// (`sharedByTensor`), so a lookup by image finds the image's own step.
  private var byTensor: [Int64: [StepID]] = [:]
  /// Input entries by their key, and by the canvas image they show.
  private var byEntryKey: [Int64: StepID] = [:]
  private var sharedByTensor: [Int64: [StepID]] = [:]
  /// Each clip frame's step: the item listing the clip (its first frame).
  private var clipItems: [StepID: StepID] = [:]
  private var greatestLineage: [Int64: Int64] = [:]
  /// The images of steps with a layer mask (a Draw Things canvas, or a merged refine's source
  /// layer): what `Project.layerMask` may find paint in.
  private(set) var layerMaskedImages: Set<Int64> = []

  init() {}

  /// `items` false leaves out History's items (their settings take longest to read).
  init(
    nodes: [TensorHistoryNode], layers: [ProjectFormat.TensorData], clips: [Clip] = [],
    moods: [TensorMoodboardData] = [], items withItems: Bool = true
  ) {
    // Each step's moodboard images with weight, which History's items count.
    var weightedMoods: [StepID: Int] = [:]
    for mood in moods where mood.weight > 0 {
      weightedMoods[StepID(lineage: mood.lineage, logicalTime: mood.logicalTime), default: 0] += 1
    }
    // The image layer: the top layer with a tensor, else the node's own field.
    var layerTensors: [StepID: (index: Int64, tensorId: Int64)] = [:]
    var allLayerTensors: [StepID: Set<Int64>] = [:]
    var maskedSteps: Set<StepID> = []
    for layer in layers where layer.tensorId > 0 {
      let id = StepID(lineage: layer.lineage, logicalTime: layer.logicalTime)
      if layer.maskId > 0 { maskedSteps.insert(id) }
      allLayerTensors[id, default: []].insert(layer.tensorId)
      if layerTensors[id].map({ layer.index > $0.index }) ?? true {
        layerTensors[id] = (layer.index, layer.tensorId)
      }
    }
    var byTime: [Int64: [StepID]] = [:]
    var profiles: [StepID: ProjectMapping.Profile] = [:]
    var clipFrames: [Int64: [(index: Int32, tensorId: Int64)]] = [:]
    var clipFrameSteps: [Int64: [StepID]] = [:]
    var clipListings: [Int64: (id: StepID, inputAudioId: Int64?)] = [:]
    // An entry's whole moodboard, in order, for its item.
    var stepMoods: [StepID: [(index: Int64, mood: HistoryItem.EntryMood)]] = [:]
    if withItems {
      for mood in moods {
        stepMoods[StepID(lineage: mood.lineage, logicalTime: mood.logicalTime), default: []].append(
          (mood.index, HistoryItem.EntryMood(shuffleId: mood.shuffleId, weight: mood.weight)))
      }
    }
    var importedEntries: [StepID] = []
    for node in nodes {
      let id = StepID(lineage: node.lineage, logicalTime: node.logicalTime)
      let tensorId =
        node.dataStored > 0 ? layerTensors[id]?.tensorId : (node.tensorId > 0 ? node.tensorId : nil)
      let profile = ProjectMapping.Profile(node.profileData)
      profiles[id] = profile
      let entryKey = profile?.entryKey
      steps[id] = Step(
        id: id, tensorId: tensorId, parent: nil, generated: node.generated,
        wallClock: node.wallClock, recordsParent: profile?.parentTensorId != nil,
        recordedParent: profile?.parentTensorId, entryKey: entryKey, reasonValue: node.reason.rawValue,
        isEntry: profile?.inputEntry == true || entryKey != nil)
      if let entryKey {
        byEntryKey[entryKey] = id
        if let tensorId { sharedByTensor[tensorId, default: []].append(id) }
      } else if let tensorId {
        byTensor[tensorId, default: []].append(id)
      }
      byTime[id.logicalTime, default: []].append(id)
      greatestLineage[id.logicalTime] = max(greatestLineage[id.logicalTime] ?? .min, id.lineage)
      if newest.map({ (id.lineage, id.logicalTime) > ($0.lineage, $0.logicalTime) }) ?? true {
        newest = id
      }
      if node.clipId >= 0, let tensorId {
        clipFrames[node.clipId, default: []].append((node.indexInAClip, tensorId))
        clipFrameSteps[node.clipId, default: []].append(id)
      }
      // A clip is listed once, by its first frame.
      if withItems, node.generated, let tensorId, node.clipId < 0 || node.indexInAClip == 0 {
        items[id] = HistoryItem(
          id: id, tensorId: tensorId, previewId: node.previewId, sidecar: Project.sidecar(for: node),
          inputTensorId: profile?.inputTensorId, moodboardCount: Int(node.shuffleDataStored),
          weightedMoodboardCount: weightedMoods[id] ?? 0)
        if node.clipId >= 0 {
          clipListings[node.clipId] = (id, profile?.inputAudioId)
        } else if let media = profile?.media {
          items[id]?.clip = .media(media, tensorId: tensorId, previewOffset: node.previewId &- tensorId)
        }
      } else if withItems, !node.generated, profile?.inputEntry == true || entryKey != nil,
                let reason = HistoryItem.EntryReason(node.reason)
      {
        // Input entries: only the steps `appendEntry` wrote, by their key, or Imported ones by
        // their image. Imported steps from before (Atelier's hidden inputs, Draw Things' own) and
        // Draw Things' Moodboard, Clear and Mask steps stay hidden, as its other inputs do.
        var item = HistoryItem(
          id: id, tensorId: entryKey ?? tensorId ?? 0, previewId: node.previewId, sidecar: Project.sidecar(for: node),
          moodboardCount: Int(node.shuffleDataStored), weightedMoodboardCount: weightedMoods[id] ?? 0)
        item.entryReason = reason
        item.isSketch = reason == .imported && profile?.sketch == true
        item.canvasTensorId = tensorId
        item.entryMask = profile?.entryMask
        item.entryMoodboard = (stepMoods[id] ?? []).sorted { $0.index < $1.index }.map(\.mood)
        item.entryMedia = profile?.moodboardMedia ?? []
        if entryKey != nil {
          items[id] = item
        } else if reason == .imported, tensorId != nil {
          items[id] = item
          importedEntries.append(id)
        }
      }
    }
    // An unkeyed Imported step is listed only when it's its image's own step.
    for id in importedEntries {
      if let tensorId = steps[id]?.tensorId, byTensor[tensorId]?.first != id { items[id] = nil }
    }
    let clipRows = Dictionary(clips.map { ($0.clipId, $0) }, uniquingKeysWith: { a, _ in a })
    for (clipId, item) in clipListings {
      let frames = (clipFrames[clipId] ?? []).sorted { $0.index < $1.index }.map(\.tensorId)
      let row = clipRows[clipId]
      let first = items[item.id]
      items[item.id]?.clip = ClipInfo(
        clipId: clipId, frames: frames, framesPerSecond: row?.framesPerSecond ?? 0,
        audioId: row.flatMap { $0.audioId > 0 ? $0.audioId : nil }, inputAudioId: item.inputAudioId,
        previewOffset: (first?.previewId ?? 0) &- (first?.tensorId ?? 0))
      for frame in clipFrameSteps[clipId] ?? [] { clipItems[frame] = item.id }
    }
    for id in Array(steps.keys) {
      let ruleParent = byTime[id.logicalTime - 1]?.filter { $0.lineage <= id.lineage }
        .max { $0.lineage < $1.lineage }
      let parent: StepID?
      if let recorded = profiles[id]?.parentTensorId, recorded == 0 {
        parent = nil
      } else if let recorded = profiles[id]?.parentTensorId, let ruleParent,
                steps[ruleParent]?.entryKey.map({ $0 == recorded })
                ?? (allLayerTensors[ruleParent]?.contains(recorded) == true)
      {
        // Earlier builds recorded a canvas's bottom layer, which every step drawn over that
        // canvas shares; Draw Things' rule picks the right one of them.
        parent = ruleParent
      } else if let recorded = profiles[id]?.parentTensorId,
                holders(of: recorded).contains(where: { $0 != id })
      {
        parent = candidate(for: recorded, child: id)
      } else {
        parent = ruleParent
      }
      steps[id]?.parent = parent
      if let parent { children[parent, default: []].append(id) }
    }
    for (id, list) in children { children[id] = list.sorted(by: isNewer) }
    layerMaskedImages = Set(maskedSteps.compactMap { steps[$0]?.tensorId })
  }

  /// Where a recorded tensor appears on more than one step (Draw Things can share one), the
  /// latest one before the child.
  private func candidate(for tensorId: Int64, child: StepID) -> StepID? {
    let candidates = holders(of: tensorId).filter { $0 != child }
    return candidates.filter { $0.logicalTime < child.logicalTime }.max { $0.logicalTime < $1.logicalTime }
      ?? candidates.first
  }

  /// Newer first: by creation time, then by key.
  func isNewer(_ a: StepID, _ b: StepID) -> Bool {
    let (x, y) = (steps[a]?.wallClock ?? 0, steps[b]?.wallClock ?? 0)
    if x != y { return x > y }
    return (a.lineage, a.logicalTime) > (b.lineage, b.logicalTime)
  }

  /// The steps a recorded parent names: the entry with that key, else the steps whose own image
  /// it is, else (that step gone) the entries showing it.
  private func holders(of key: Int64) -> [StepID] {
    if let entry = byEntryKey[key] { return [entry] }
    return byTensor[key] ?? sharedByTensor[key] ?? []
  }

  /// The step holding the image `tensorId`, or the input entry keyed by it. The image's own step
  /// comes before an entry that shows it; that entry only when the image's step is gone.
  func step(tensorId: Int64) -> StepID? {
    byTensor[tensorId]?.first ?? byEntryKey[tensorId] ?? sharedByTensor[tensorId]?.first
  }

  /// Every step whose own image is `tensorId` (Draw Things can share one), or the entry keyed by it.
  func steps(tensorId: Int64) -> [StepID] {
    byTensor[tensorId] ?? byEntryKey[tensorId].map { [$0] } ?? []
  }

  /// The item listing the clip whose frame is the image `tensorId` (the clip's first frame), when
  /// it's a clip frame.
  func clipItem(frame tensorId: Int64) -> StepID? {
    byTensor[tensorId]?.lazy.compactMap { clipItems[$0] }.first
  }

  /// `id`, its parent, and so on to the first step.
  func ancestry(of id: StepID) -> [StepID] {
    var line: [StepID] = []
    var seen: Set<StepID> = []
    var next: StepID? = steps[id] != nil ? id : nil
    while let step = next {
      // A loop in the links, which should never be, ends the line where it comes back round.
      guard seen.insert(step).inserted else {
        Log.once(Log.history, site: "ancestry", "the parents above \(id.lineage)/\(id.logicalTime) loop at \(step.lineage)/\(step.logicalTime)")
        break
      }
      line.append(step)
      next = steps[step]?.parent
    }
    return line
  }

  /// The main line: the newest step's ancestry, newest first.
  var mainLine: [StepID] { newest.map(ancestry(of:)) ?? [] }

  /// Draw Things' "sacred" step at a step number: the one with the greatest lineage there.
  func sacredStep(at logicalTime: Int64) -> StepID? {
    greatestLineage[logicalTime].map { StepID(lineage: $0, logicalTime: logicalTime) }
  }

  /// The sacred step at every step number, first to last (what Draw Things' slider walks).
  var sacredLine: [StepID] {
    greatestLineage.keys.sorted().compactMap(sacredStep(at:))
  }

  /// Every generated step, newest first.
  var itemsNewestFirst: [HistoryItem] {
    items.keys.sorted(by: isNewer).compactMap { items[$0] }
  }

  /// The nearest generated step at or above `id`.
  func visibleAncestor(of id: StepID) -> StepID? {
    ancestry(of: id).first { items[$0] != nil }
  }

  /// The generated step standing for `id` in the views: itself, else the clip it's a frame of,
  /// else the nearest generated step below it (newest first), else the nearest above it.
  func representative(of id: StepID) -> StepID? {
    if items[id] != nil { return id }
    // A clip is current at its last frame; the clip stands for it, not a run that follows it.
    if let clip = clipItems[id] { return clip }
    var queue = children[id] ?? []
    var seen: Set<StepID> = [id]
    while !queue.isEmpty {
      let step = queue.removeFirst()
      guard seen.insert(step).inserted else {
        Log.once(Log.history, site: "representative", "the children below \(id.lineage)/\(id.logicalTime) reach \(step.lineage)/\(step.logicalTime) twice")
        continue
      }
      if items[step] != nil { return step }
      queue += children[step] ?? []
    }
    return visibleAncestor(of: id)
  }
}

/// A clip's frames and sound, as Draw Things records them: a step per frame and a `clip` row.
nonisolated struct ClipInfo: Hashable, Sendable {
  var clipId: Int64
  /// Each frame's image tensor, in order.
  var frames: [Int64]
  var framesPerSecond: Double
  /// The soundtrack's `audio_<id>` tensor.
  var audioId: Int64?
  /// The audio file the run took (H3 Ref2VA, LongCat), as an `audio_<id>` tensor.
  var inputAudioId: Int64?
  /// What every frame's preview id adds to its tensor id (the moodboard's part, `pushHistory`).
  var previewOffset: Int64 = 0
  /// A video brought in from outside (`Media`): its frames are in its file, not the project, and
  /// `frames` holds only the first, the step's own image. `clipId` is -1: there's no clip row.
  var media: Media.Record?

  /// Frame `index`'s thumbnail id.
  func previewId(_ index: Int) -> Int64 { frames[index] &+ previewOffset }

  /// How many frames it has: an imported video's file's, else its steps'.
  var frameCount: Int { media?.frameCount ?? frames.count }

  /// Seconds.
  var duration: Double { framesPerSecond > 0 ? Double(frameCount) / framesPerSecond : 0 }

  /// The clip an imported video's step stands for.
  static func media(_ record: Media.Record, tensorId: Int64, previewOffset: Int64) -> ClipInfo {
    ClipInfo(clipId: -1, frames: [tensorId], framesPerSecond: record.framesPerSecond, previewOffset: previewOffset, media: record)
  }
}

nonisolated enum ProjectError: LocalizedError {
  case badImage
  case writeFailed
  /// It closed (renamed or deleted) while something was being saved into it (`Project.writeFailure`).
  case closed
  /// An edited step's real noise, histograms or LUT aren't in the project, or aren't what it
  /// recorded (`Project.editContext(for:)`).
  case missingEditData

  var errorDescription: String? {
    switch self {
    case .badImage: "The image couldn't be converted."
    case .writeFailed: "The project file couldn't be written."
    case .closed: "The project was renamed or deleted while this was being saved into it."
    case .missingEditData: "The edit's grain, reference or LUT data is missing from the project."
    }
  }
}

/// Conversion between Draw Things' image tensors (`[1, H, W, 3]` in [-1, 1]) and CGImages.
nonisolated enum ImageTensor {
  /// The RGB channels of a decoded image. Some decoders (Qwen Image 2.1) return ARGB with alpha
  /// first; Draw Things keeps only the RGB part (`ImageConverter.imageAndMask`).
  static func rgb(_ tensor: Tensor<FloatType>) -> Tensor<FloatType> {
    let shape = tensor.shape
    guard shape.count == 4, shape[3] == 4 else { return tensor }
    return tensor[0..<shape[0], 0..<shape[1], 0..<shape[2], 1..<4].copied()
  }

  static func cgImage(from tensor: Tensor<FloatType>) -> CGImage? {
    let shape = tensor.shape
    guard shape.count == 4, shape[0] >= 1, shape[3] >= 3 else { return nil }
    let height = shape[1]
    let width = shape[2]
    let channels = shape[3]
    var rgba = [UInt8](repeating: 255, count: width * height * 4)
    tensor.withUnsafeBytes { raw in
      rgba.withUnsafeMutableBufferPointer { out in
        writeRGB(raw.bindMemory(to: FloatType.self), channels: channels, pixels: width * height, into: out)
      }
    }
    guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
    return CGImage(
      width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
      provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
  }

  /// Pixels per chunk of `writeRGB`: small enough that a chunk's floats stay in cache.
  private static let chunkPixels = 16384

  /// Writes the color of `pixels` pixels of `channels` values in [-1, 1] into the RGB bytes of
  /// `rgba`, leaving its alpha bytes alone. Each value `v` becomes `(v + 1) · 127.5` in Float,
  /// rounded half away from zero and clamped to 0…255: for every finite value the same byte as
  /// `UInt8(clamping: Int(((v + 1) * 127.5).rounded()))`; +∞ gives 255, −∞ and NaN give 0.
  /// Clamping comes first so the rounding only sees values ≥ 0, where adding 0.5 and truncating
  /// rounds half away from zero (vDSP's rounding conversion leaves ties unspecified). ARGB tensors
  /// (see `rgb`) have the color after the alpha channel.
  static func writeRGB(_ values: UnsafeBufferPointer<FloatType>, channels: Int, pixels: Int, into rgba: UnsafeMutableBufferPointer<UInt8>) {
    precondition(MemoryLayout<FloatType>.size == 2, "ImageTensor.writeRGB reads tensors as 16-bit floats")
    guard pixels > 0, let source = values.baseAddress, let destination = rgba.baseAddress else { return }
    let first = channels == 4 ? 1 : 0
    let chunks = (pixels + chunkPixels - 1) / chunkPixels
    nonisolated(unsafe) let input = source
    nonisolated(unsafe) let output = destination
    DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
      let start = chunk * chunkPixels
      let count = min(chunkPixels, pixels - start)
      let length = count * channels
      var floats = [Float](repeating: 0, count: length)
      floats.withUnsafeMutableBufferPointer { scratch in
        let f = scratch.baseAddress!
        let chunkValues = input + start * channels
        var from = vImage_Buffer(
          data: UnsafeMutableRawPointer(mutating: chunkValues), height: 1, width: vImagePixelCount(length), rowBytes: length * MemoryLayout<FloatType>.size)
        var to = vImage_Buffer(data: f, height: 1, width: vImagePixelCount(length), rowBytes: length * MemoryLayout<Float>.size)
        // Widening a half to a float is exact, so converting here gives the same floats.
        if vImageConvert_Planar16FtoPlanarF(&from, &to, vImage_Flags(kvImageDoNotTile)) != kvImageNoError {
          for index in 0..<length { f[index] = Float(chunkValues[index]) }
        }
        var one: Float = 1
        var scale: Float = 127.5
        var low: Float = 0
        var high: Float = 255
        var half: Float = 0.5
        let n = vDSP_Length(length)
        vDSP_vsadd(f, 1, &one, f, 1, n)
        vDSP_vsmul(f, 1, &scale, f, 1, n)
        vDSP_vclip(f, 1, &low, &high, f, 1, n)
        vDSP_vsadd(f, 1, &half, f, 1, n)
        for c in 0..<3 {
          vDSP_vfixu8(f + first + c, vDSP_Stride(channels), output + start * 4 + c, 4, vDSP_Length(count))
        }
      }
    }
  }

  static func tensor(from image: CGImage) -> Tensor<FloatType>? {
    let width = image.width
    let height = image.height
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    guard
      let context = CGContext(
        data: &rgba, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    var tensor = Tensor<FloatType>(.CPU, .NHWC(1, height, width, 3))
    tensor.withUnsafeMutableBytes { raw in
      let values = raw.bindMemory(to: FloatType.self)
      for pixel in 0..<(width * height) {
        for c in 0..<3 {
          values[pixel * 3 + c] = FloatType(Float(rgba[pixel * 4 + c]) / 127.5 - 1)
        }
      }
    }
    return tensor
  }

  /// Frames as one `[n, height, width, 3]` tensor in [-1, 1], as the engine takes a clip
  /// (`ReferenceVideo`), each drawn at `width`×`height`. One frame's pixels are converted at a
  /// time, so the only large buffer is the tensor itself.
  static func tensor(frames: [CGImage], width: Int, height: Int) -> Tensor<FloatType>? {
    guard !frames.isEmpty, width > 0, height > 0 else { return nil }
    var rgba = [UInt8](repeating: 0, count: width * height * 4)
    var tensor = Tensor<FloatType>(.CPU, .NHWC(frames.count, height, width, 3))
    let frameSize = width * height * 3
    for (index, frame) in frames.enumerated() {
      let drawn = rgba.withUnsafeMutableBytes { raw -> Bool in
        guard
          let context = CGContext(
            data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return false }
        // The buffer still holds the frame before, which a transparent pixel would show.
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
      }
      guard drawn else { return nil }
      tensor.withUnsafeMutableBytes { raw in
        let values = raw.bindMemory(to: FloatType.self)
        let start = index * frameSize
        for pixel in 0..<(width * height) {
          for c in 0..<3 {
            values[start + pixel * 3 + c] = FloatType(Float(rgba[pixel * 4 + c]) / 127.5 - 1)
          }
        }
      }
    }
    return tensor
  }

  static func jpeg(_ image: CGImage, quality: Double) -> [UInt8]? {
    encode(image, type: .jpeg, properties: [kCGImageDestinationLossyCompressionQuality: quality])
  }

  /// With `properties` (ImageIO's metadata dictionaries) written into the file.
  static func png(_ image: CGImage, properties: [CFString: Any] = [:]) -> Data? {
    encode(image, type: .png, properties: properties).map { Data($0) }
  }

  static func tiff(_ image: CGImage) -> Data? {
    encode(image, type: .tiff, properties: [:]).map { Data($0) }
  }

  private static func encode(_ image: CGImage, type: UTType, properties: [CFString: Any])
    -> [UInt8]?
  {
    let data = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        data as CFMutableData, type.identifier as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(destination, image, properties as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return [UInt8](data as Data)
  }

  /// The grid thumbnail: at least half size, more until the short side is near 384 (the engine's
  /// downsampleImage).
  static func downsampled(_ image: CGImage) -> CGImage? {
    let scale = max(min(image.width, image.height) / 384, 2)
    let width = image.width / scale
    let height = image.height / scale
    guard width > 0, height > 0,
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()
  }
}
