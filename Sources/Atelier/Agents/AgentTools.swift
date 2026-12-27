#if os(macOS)
@preconcurrency import _MediaGenerationKit
import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
@preconcurrency import ModelZoo
import Observation
import SwiftUI

/// The tools Atelier offers agents over MCP. Generation runs through Create like a press of
/// Generate (progress and previews on the canvas, saved to the current project, one run at a
/// time) and leaves the Create screen's prompt, inspector and moodboard alone;
/// `get_create_screen` and `set_create_screen` read and change them, so an agent and the user
/// can work on the same screen. `edit_image` (`AgentToolsEditImage.swift`) is the one that runs
/// off the canvas, leaving the whole screen as it is.
@MainActor
@Observable
final class AgentTools {
  nonisolated struct Progress {
    var step: Int
    var total: Int?
    var message: String
    /// Queued behind other runs, not started yet.
    var isQueued = false
  }

  /// One run of a job tool (`jobTools`). A run outlives the call that started it: `background`
  /// or a task (`AgentTasks`) returns its id at once, and a waiting call whose client hangs up
  /// leaves it running for `get_job`.
  @MainActor
  @Observable
  final class Job {
    let id: String
    /// The tool that started it.
    let tool: String
    /// What list_jobs shows: a generate or edit_image job's prompt, else what it does ("Match colors of step 12").
    let label: String
    /// A match_colors job's step, so a second call for it joins this one.
    let colorMatch: ColorMatch.Job?
    /// An edit_image_look job's edit, likewise.
    let edit: Edit.Job?
    /// An extract_depth_map job's image, likewise.
    let depthMap: DepthMap.Job?
    /// A keep_unchanged_pixels job's step, original and settings, likewise.
    let snapback: Snapback.Job?
    let startedAt = Date()
    /// When its progress or outcome last changed: a task's `lastUpdatedAt`.
    var updatedAt = Date()
    var progress = Progress(step: 0, total: nil, message: "Starting", isQueued: true)
    /// Checked its arguments and joined the queue (or failed doing so).
    var accepted = false
    var result: [String: Any]?
    var error: String?
    var wasCancelled = false
    var finishedAt: Date?
    @ObservationIgnored var task: Task<Void, Never>?
    /// The waiting call's progress stream, while there is one.
    @ObservationIgnored var onProgress: ((Progress) -> Void)?

    init(
      id: String, tool: String, label: String, colorMatch: ColorMatch.Job? = nil, edit: Edit.Job? = nil, depthMap: DepthMap.Job? = nil,
      snapback: Snapback.Job? = nil
    ) {
      self.id = id
      self.tool = tool
      self.label = label
      self.colorMatch = colorMatch
      self.edit = edit
      self.depthMap = depthMap
      self.snapback = snapback
    }

    /// Whether answers name it by what it does (`label`) rather than a prompt.
    var isLabelled: Bool {
      tool == "match_colors" || tool == "edit_image_look" || tool == "crop_image" || tool == "heal_image" || tool == "extract_depth_map"
        || tool == "keep_unchanged_pixels" || tool == "upscale"
    }

    var status: String {
      if result != nil { return "done" }
      if wasCancelled { return "cancelled" }
      if error != nil { return "failed" }
      return progress.isQueued ? "waiting" : "running"
    }
  }

  /// Wakes a wait for a job when its time is up.
  @MainActor
  @Observable
  final class Deadline {
    var hasPassed = false
  }

  nonisolated struct ToolError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
  }

  let create: CreateModel
  let presets: PresetStore
  /// What an agent's run is doing, for the Agents settings tab.
  private(set) var activity: String?
  private(set) var lastResult: String?
  /// Jobs by id; finished ones are kept for an hour, at most `AgentTasks.finishedLimit` of them.
  @ObservationIgnored private var jobs: [String: Job] = [:]

  /// The tools that run as jobs: the ones get_job, list_jobs and cancel_job know, and the only
  /// ones that answer a client declaring the Tasks extension with a task.
  static let jobTools: Set<String> = [
    "generate", "edit_image", "match_colors", "keep_unchanged_pixels", "extract_depth_map", "edit_image_look", "crop_image", "heal_image",
    "upscale",
  ]

  /// The Edit screen's profile library when the app hands it over (`grainProfiles`).
  @ObservationIgnored private var injectedGrainProfiles: GrainProfileStore?
  /// The skills the server serves, for list_skills and read_skill.
  let skills: SkillStore?

  init(create: CreateModel, presets: PresetStore, grainProfiles: GrainProfileStore? = nil, skills: SkillStore? = nil) {
    self.create = create
    self.presets = presets
    injectedGrainProfiles = grainProfiles
    self.skills = skills
  }

  // MARK: - Definitions

  /// Every tool, as tools/list gives them: the ones here, then the canvas edit tools
  /// (`AgentToolsCanvasEdit.swift`), edit_image, crop_image and heal_image
  /// (`AgentToolsEditImage.swift`), rate_image (`AgentToolsRating.swift`) and upscale
  /// (`AgentToolsUpscale.swift`).
  static let definitions: [[String: Any]] =
    baseDefinitions + canvasEditDefinitions + [editImageDefinition, cropImageDefinition, healImageDefinition, rateImageDefinition, upscaleDefinition]

  private static let baseDefinitions: [[String: Any]] = [
    [
      "name": "list_models",
      "title": "List models",
      "description":
        "Lists the models downloaded in Atelier (file, name, family), which one is selected in the app, and whether each takes reference images (edit models, FLUX.2, Qwen Image 2.1). Video models say so, with their frame rate, the inputs they take (first_frame: input_image; last_frame: the first reference image; references; reference_video: a clip from History, generate's reference_video; audio) and whether they make sound. vae_default is the model's own VAE file, and vaes the other VAE files it can use (file, name, decoder_only: it only decodes, and input images still go in through the model's own encoder), for settings' autoencoder; vae_unavailable_reason says why none can be used (its own VAE file is missing).",
      "inputSchema": ["type": "object", "properties": [String: Any]()],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "list_loras",
      "title": "List LoRAs",
      "description":
        "Lists the LoRAs downloaded on this Mac: file (for generate's settings.loras), name, version (the model family it's for, named as list_models names them), versions (every family it applies to: a MiniMax H3 LoRA can be for both H3 Image and H3 video; an Ideogram 4 LoRA trained for one version lists only Ideogram 4 or Ideogram 4.6 and applies only to models of that version, while one that lists both fits both), prefix and trigger_words (words to put in the prompt), default_weight and weight_range ([lower, upper]). With model, only the LoRAs the engine applies to that model (it skips any other), by the model's own family: a refiner's isn't counted. When the model's family isn't known, every LoRA is listed and note says so.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "model": ["type": "string", "description": "Model file or name; only LoRAs that apply to it. See list_models."]
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "list_presets",
      "title": "List presets",
      "description":
        "Lists Atelier's saved presets: name, the model it belongs to (null means any model), whether it's that model's default, and the settings it sets.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "model": ["type": "string", "description": "Only presets usable with this model file."]
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "get_settings",
      "title": "Get settings",
      "description":
        "Returns the full settings `generate` would use for a model (its recommended settings plus its default preset, then `preset` if given), as Draw Things configuration JSON. Use it to see which keys `generate`'s `settings` accepts.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "model": ["type": "string", "description": "Model file or name. Defaults to the model selected in the app."],
          "preset": ["type": "string", "description": "A preset name to apply on top."],
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "get_create_screen",
      "title": "Get Create screen",
      "description":
        "Returns what's on Atelier's Create screen right now: the selected model, prompt, negative prompt, the selected style (Generate writes the prompt into its template; styled_prompt is the result), `trigger_words` (the selected LoRAs' trigger words, each {lora, word, on}: Generate puts the ones turned on in front of the prompt; until changed, only each LoRA's first word is on), seed and whether it's random, the image count, every inspector setting as Draw Things configuration JSON, the settings that differ from the model's defaults, how many reference images there are and `moodboard` (each one's position, id, size, weight and the Picture number a prompt calls it by, as get_moodboard lists them), and `canvas`: the canvas image (its history step and size), the frame (output size), the region of the image it shows (source pixels, from the top left), its zoom and offset, the canvas mode, the mask summary and Merge into Image, and, at the top level beside `canvas`, `reference_video` (H3 Ref2VA in Edit mode with a clip on the canvas: its history_step and frames, the reference video Generate sends as <Video 1>; null otherwise), and `labels` (MiniMax H3 Ref2VA: each reference Generate would send, in order, with the labels the prompt calls it by, e.g. [\"Audio 1\", \"Video 1\"], and where it is: canvas, a moodboard position, or audio_box; null for other models). The user may have changed any of it since your last call.",
      "inputSchema": ["type": "object", "properties": [String: Any]()],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "set_create_screen",
      "title": "Change Create screen",
      "description": """
        Changes Atelier's Create screen live, as if the user had edited it: the model, prompt, \
        negative prompt, seed and inspector settings. Only what you pass changes. Applied in \
        order: `model` (keeps the current settings, like picking it in the app), `preset` and \
        `reset_settings` (both start from the model's defaults), then `settings`, then the \
        explicit fields. The user can undo setting changes with ⌘Z. Returns the screen as \
        get_create_screen does. To generate what's on the screen, call generate with \
        use_app_settings true and no prompt.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "model": ["type": "string", "description": "Model file or name to select (see list_models)."],
          "prompt": ["type": "string"],
          "negative_prompt": ["type": "string"],
          "preset": ["type": "string", "description": "A preset to apply, as the inspector's Presets menu does (see list_presets). A preset for another model selects that model."],
          "reset_settings": ["type": "boolean", "description": "Put every setting back to the model's defaults (with its default preset) first."],
          "settings": ["type": "object", "description": "Settings to change, as Draw Things configuration JSON keys (see get_create_screen), e.g. {\"sampler\": 1, \"scheduler\": \"karras\", \"shift\": 3}. scheduler takes a ComfyUI scheduler name (default = the sampler's own, simple, sgm_uniform, normal, karras, exponential, linear_quadratic, beta). sampler is a Draw Things sampler number, or 100 DPM++ 2M SDE, 101 Res Multistep, 102 Heun (two model passes a step), 103 ER-SDE (ComfyUI's samplers; not on Stable Cascade or MiniMax H3 video). Self-Refine (image models): selfRefine true/false, selfRefineStart and selfRefineEnd (0-based steps, inclusive), selfRefineSubsteps (extra model passes per refined step), selfRefineThreshold, selfRefinePerturb (0-1); it runs with Euler A, DDIM, DPM++ 2M (and their Trailing/AYS forms), DPM++ 2M SDE, Res Multistep, Heun and ER-SDE, not with other samplers or TeaCache on. emptyPictureSteps (MiniMax H3 Image text to image): how many first steps also see an empty picture, which softens over-sharp detail; 0 (the default) is off, 2 is KJNodes' setting. keepUnchangedPixels (edits of the canvas with an edit model, or strength below 1; not with a mask): put back the pixels the edit didn't change; on by default for Ideogram 4.6 dev only. autoencoder: a VAE file from list_models' vaes for the model (on a server, one of the server's), or null for the model's own; one that doesn't fit is refused. Keys you leave out keep their current values."],
          "width": ["type": "integer", "description": "Pixels, rounded to a multiple of 64."],
          "height": ["type": "integer", "description": "Pixels, rounded to a multiple of 64."],
          "steps": ["type": "integer"],
          "guidance_scale": ["type": "number"],
          "strength": ["type": "number", "description": "0–1."],
          "num_frames": ["type": "integer", "description": "Video models: how many frames, snapped to the counts the model takes."],
          "seconds": ["type": "number", "description": "Video models: how long, instead of num_frames."],
          "seed": ["type": "integer", "minimum": 0, "maximum": 4_294_967_295, "description": "Sets the seed and turns off Random, so every Generate uses it."],
          "random_seed": ["type": "boolean", "description": "true: a new seed for every Generate (the Random checkbox). false: keep the current seed."],
          "count": ["type": "integer", "description": "How many images each press of Generate makes: 1, 2, 3, 4, 6, 8, 12 or 16."],
          "layout_editor": ["type": "boolean", "description": "Open (true) or close (false) the Layout editor, which draws a layout prompt's boxes on the canvas. Only for models that take layout prompts (FLUX.3, Ideogram 4, Ideogram 4.6 dev, MOSS Image). While it's open, a new layout prompt moves the boxes on screen."],
          "canvas_mode": ["type": "string", "enum": ["generate", "edit"], "description": "The canvas's Generate / Edit switch: Edit sends the canvas (and its mask) to the model. set_canvas_image switches to Edit."],
          "trigger_words": [
            "type": "array",
            "description": "Turn the selected LoRAs' trigger words on or off (get_create_screen lists them). Generate puts the ones turned on in front of the prompt, except words the prompt already has, JSON prompts (Ideogram 4 and 4.6, MOSS Image layouts) and LoRAs for another model family. Applied after `settings`, so a LoRA added there can be included.",
            "items": [
              "type": "object",
              "properties": [
                "lora": ["type": "string", "description": "The LoRA's file or name."],
                "word": ["type": "string"],
                "on": ["type": "boolean"],
              ],
              "required": ["lora", "word", "on"],
            ],
          ],
          "merge_into_image": ["type": "boolean", "description": "Merge into Image: an Edit run on part of the image, past its edges or with a mask puts its result back into the whole image (true, the default) instead of saving just the frame."],
        ],
      ],
    ],
    [
      "name": "set_canvas_image",
      "title": "Put an image on the canvas",
      "description": """
        Puts an image on the Create screen's canvas, as clicking it in History or dropping it \
        there does: fitted to the frame, in Edit mode. Give a History step (see list_history), \
        which the next run then follows and which comes back with the mask it last had on the \
        canvas (`mask: false` leaves it off), or an image file or data: URL, which has no mask, \
        or `blank: "white"` for a new sketch: an opaque white image the size of the frame to \
        paint on (set_canvas_paint). \
        Returns the canvas as get_create_screen's `canvas` describes it, with mask_restored. \
        Then paint a mask (set_canvas_mask, auto_mask), pick a region (set_canvas_region, or \
        set_canvas_frame around a box or the mask), or generate with use_canvas.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "history_step": ["type": "integer", "description": "A history step from list_history or generate (images only; not a video)."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "image": ["type": "string", "description": "Instead: path to an image, or a data: URL."],
          "mask": ["type": "boolean", "description": "With history_step: bring back the step's mask (the default). False puts the image there with no mask."],
          "blank": ["type": "string", "enum": ["white"], "description": "Instead: a new sketch, an opaque white image the size of the frame (New Sketch in the app)."],
        ],
      ],
    ],
    [
      "name": "set_canvas_paint",
      "title": "Paint colors on the canvas",
      "description": """
        Paints colors on the canvas image, as Brush on the Color layer does: a layer over the image that \
        the next Edit run takes as part of its input (it doesn't change the mask; at Strength \
        100% with no mask the run replaces it, so lower `strength` or mask what to regenerate). \
        Coordinates are the canvas image's pixels from its top left (see get_create_screen's \
        canvas.source_size). Applied in order: `clear`, then `shapes`, then `fill_from_mask` \
        (what the mask covers, filled). Colors are \"#RRGGBB\" or \"#RRGGBBAA\"; `color` is \
        the default for shapes without one and for the fill (else the app's paint color). The \
        whole call is one ⌘Z step, “Agent Paint”. Returns has_paint, the number of strokes and \
        the painted bounds. Needs an image on the canvas (set_canvas_image, or blank: "white" \
        for a sketch) in Edit mode. To point an edit model at what to replace, fill the mask \
        with a flat color the picture doesn't have (fill_from_mask with color "#00FF00") and \
        name that color in the prompt (“replace the green area with the face from Picture 2”): \
        paint is only the run's input, so none of it is left outside the mask.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "shapes": [
            "type": "array",
            "description": "Shapes to paint: {\"shape\": \"rect\" or \"ellipse\", \"x\", \"y\", \"width\", \"height\"}, {\"shape\": \"polygon\", \"points\": [[x, y], …]} (3 points or more), or {\"shape\": \"stroke\", \"points\": [[x, y], …], \"radius\"} (a brush stroke, radius in image pixels, default 8). Each may have its own `color`, or `erase: true` to take paint away instead.",
            "items": [
              "type": "object", "required": ["shape"],
              "properties": [
                "shape": ["type": "string", "enum": ["rect", "ellipse", "polygon", "stroke"]],
                "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"]]],
                "radius": ["type": "number"],
                "color": ["type": "string"],
                "erase": ["type": "boolean"],
              ],
            ],
          ],
          "color": ["type": "string", "description": "The default color, \"#RRGGBB\" or \"#RRGGBBAA\"."],
          "fill_from_mask": ["type": "boolean", "description": "Fill what the canvas mask covers with `color`, after the shapes. The mask stays."],
          "clear": ["type": "boolean", "description": "Clear the paint, first. Alone, it just clears it."],
          "hidden": ["type": "boolean", "description": "Hide (true) or show (false) the mask and the paint together, last, as the app's Show/Hide Mask and Paint does: hidden, they're kept but not drawn, and runs go as if there were neither. Any other change shows them first. Alone, it just hides or shows them."],
        ],
      ],
    ],
    [
      "name": "set_canvas_mask",
      "title": "Paint the canvas mask",
      "description": """
        Paints the mask on the canvas image: the area an Edit run regenerates. Coordinates are \
        the canvas image's pixels from its top left (see get_create_screen's canvas.source_size). \
        Applied in order: `clear`, then `from_history_step`, `image` and `shapes` (by `mode`: \
        replace the mask, the default, add to it or subtract from it), then `invert`. \
        `from_history_step` takes another image's mask (see list_history's has_mask), stretched \
        to fill the canvas image when the sizes differ. The whole call is one ⌘Z step, \
        “Agent Mask”, and shows on the canvas as it happens. Returns the mask summary \
        (get_canvas_mask's). Needs an image on the canvas (set_canvas_image) in Edit mode.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "image": ["type": "string", "description": "A mask image the size of the canvas image (path or data: URL): white (opaque, light) regenerates; transparent or black keeps."],
          "shapes": [
            "type": "array",
            "description": "Shapes to paint: {\"shape\": \"rect\" or \"ellipse\", \"x\", \"y\", \"width\", \"height\"} or {\"shape\": \"polygon\", \"points\": [[x, y], …]} (3 points or more).",
            "items": [
              "type": "object", "required": ["shape"],
              "properties": [
                "shape": ["type": "string", "enum": ["rect", "ellipse", "polygon"]],
                "x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"],
                "points": ["type": "array", "items": ["type": "array", "items": ["type": "number"]]],
              ],
            ],
          ],
          "from_history_step": ["type": "integer", "description": "A history step whose mask (the one it last had on the canvas) to use, stretched to fill the canvas image."],
          "from_history_step_id": AgentStepName.idSchema("from_history_step"),
          "mode": ["type": "string", "enum": ["replace", "add", "subtract"], "description": "What `from_history_step`, `image` and `shapes` do to the mask there is. Default replace."],
          "invert": ["type": "boolean", "description": "Flip the mask over the whole image, last."],
          "clear": ["type": "boolean", "description": "Clear the mask, first. Alone, it just clears it."],
          "hidden": ["type": "boolean", "description": "Hide (true) or show (false) the mask and the paint together, last, as the app's Show/Hide Mask and Paint does: hidden, they're kept but not drawn, and runs (generate use_canvas included) go as if there were neither. Any other change shows them first. Alone, it just hides or shows them."],
        ],
      ],
    ],
    [
      "name": "get_canvas_mask",
      "title": "Get canvas mask",
      "description": """
        Shows the canvas mask: `overlay` (the default) is the canvas image with the mask tinted \
        red, the frame (what a run sees) outlined in yellow and anything outside the image \
        hatched; `mask` is the mask itself, white on black at the canvas image's size, as \
        set_canvas_mask takes it; `both` returns both. Comes with a summary: has_mask, the \
        image size, coverage (share of the image painted), the painted bounds, \
        coverage_in_region (share of what the frame shows) and whether the next run sends it. \
        With `history_step`, shows that image's remembered mask instead (over that image, no \
        frame), leaving the canvas alone.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "history_step": ["type": "integer", "description": "A history step (see list_history) whose remembered mask to show. Omit for the canvas."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "view": ["type": "string", "enum": ["overlay", "mask", "both"]],
          "max_size": ["type": "integer", "description": "Long side of the returned images in pixels, 256–2048. Default 1024."],
          "save_to": ["type": "string", "description": "Also write the full-size PNGs to this file or folder."],
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "auto_mask",
      "title": "Select what to mask",
      "description": """
        Selects part of the canvas image and puts it into the mask, as the Select tool does: \
        `subject: true` picks the image's subject with Apple's Vision (with one point, the \
        subject under it), needing no download; otherwise SAM 2.1 selects what `points` (each \
        including, or with positive false excluding, what's under it) and a `box` outline. \
        Coordinates are the canvas image's pixels from its top left. `mode` is replace (the \
        default), add or subtract, as for set_canvas_mask. One ⌘Z step, “Agent Mask”. Returns \
        get_canvas_mask's overlay and summary, plus selected_pixels, SAM's score and the time \
        taken. There's no text prompt: to select by a description, look at the image \
        (get_image) and pass a point on what you mean (find_faces gives a face's center). A \
        selection hugs its subject: grow_canvas_mask gives an edit room to blend in.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "points": [
            "type": "array",
            "items": [
              "type": "object", "required": ["x", "y"],
              "properties": ["x": ["type": "number"], "y": ["type": "number"], "positive": ["type": "boolean", "description": "false excludes what's under it. Default true."]],
            ],
          ],
          "box": [
            "type": "object", "required": ["x", "y", "width", "height"],
            "properties": ["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]],
          ],
          "subject": ["type": "boolean", "description": "Select the subject with Vision instead of SAM: all subjects, or with one point the one under it. Takes no box."],
          "mode": ["type": "string", "enum": ["replace", "add", "subtract"], "description": "Default replace."],
          "size": ["type": "string", "enum": ["tiny", "small", "large"], "description": "Which SAM 2.1 to use. Default: the one picked in the Select tool (Small unless changed)."],
        ],
      ],
    ],
    [
      "name": "set_canvas_region",
      "title": "Choose the canvas region",
      "description": """
        Zooms and moves the canvas so the frame shows part of the image, as zooming and dragging \
        it does: an Edit run then regenerates just that region, at the frame's full resolution, \
        and with Merge into Image puts it back into the whole image. Pass one of: `region` \
        (source pixels from the top left; grown about its center to the frame's shape, never \
        cropped), `fit`, `fill` (covering the frame, centered, the longer side cropped), \
        `actual_size` (1 image pixel per frame pixel, keeping the center), or \
        `scale` (frame pixels per image pixel) with an optional `center`. The frame size stays \
        unless `size_to_region` is true. Returns the canvas, with the region the frame actually \
        shows: larger or smaller than asked when the zoom needed is outside 0.05×–32×. To frame \
        a box or the mask with padding, at a shape and a zoom you name, use set_canvas_frame, \
        which works the region and the output size out.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "region": [
            "type": "object", "required": ["x", "y", "width", "height"],
            "properties": ["x": ["type": "number"], "y": ["type": "number"], "width": ["type": "number"], "height": ["type": "number"]],
          ],
          "fit": ["type": "boolean", "description": "Fit the whole image in the frame."],
          "fill": ["type": "boolean", "description": "Cover the frame with the image, centered, cropping its longer side (how images opened, pasted or dropped are placed)."],
          "actual_size": ["type": "boolean", "description": "Actual size, keeping what's in the middle."],
          "scale": ["type": "number", "description": "Frame pixels per image pixel, 0.05–32."],
          "center": ["type": "array", "items": ["type": "number"], "description": "With scale: the image point [x, y] to put in the middle of the frame. Default: what's there now."],
          "size_to_region": ["type": "boolean", "description": "With region or fit: first set the output size to the region's shape at about the current pixel count (multiples of 64). A setting change, undoable with ⌘Z."],
        ],
      ],
    ],
    [
      "name": "import_video",
      "title": "Import video",
      "description": """
        Brings a video file on this Mac into the current Atelier project, as dropping it on the \
        canvas does: the file is copied (cloned on the same drive) into the project's media \
        folder and one Imported step, its first frame, stands for it, after `after_step` \
        (default the current step). It becomes the current step. MiniMax H3 Ref2VA can then \
        take it as generate's reference_video. Returns history_step, step_id, frames, \
        frames_per_second, width, height and has_audio. Only for agents on this Mac.
        """,
      "inputSchema": [
        "type": "object",
        "required": ["path"],
        "properties": [
          "path": ["type": "string", "description": "A video file (MOV, MP4, M4V)."],
          "after_step": ["type": "integer", "description": "The history step it follows. Default the current step."],
          "after_step_id": AgentStepName.idSchema("after_step"),
        ],
      ],
    ],
    [
      "name": "list_history",
      "title": "List history",
      "description":
        "Lists the newest images and videos in the current Atelier project, newest first: history step and step_id, prompt (shortened), model, seed, size, star rating (rate_image sets it), whether it's a video, and has_mask (it remembers a mask: set_canvas_image brings it back, set_canvas_mask from_history_step applies it, get_canvas_mask history_step shows it). Includes what the user generated themselves, and input entries (kind \"input\", with a reason: imported, moodboard, cleared, mask or draw): the canvas and moodboard as they were before runs, which aren't runs themselves and have no settings of their own. A video says how long it is (frames, frames_per_second, has_audio); one brought in from outside (import_video) is imported: true, with its source_name, and has no model or settings. Use get_image to look at one. A step number can name several steps: a new branch takes the numbers its sibling branches have, and deleting a step renumbers the ones after it. step_id names one step for good: every tool taking a step number (history_step, from_history_step, …) takes it as the same name plus _id (history_step_id, …), and a number naming more than one step is refused with each one's step_id.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "limit": ["type": "integer", "description": "How many to list. Default 20."]
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "get_image",
      "title": "Get image",
      "description":
        "Returns an image so you can see it: the image a generate or edit_image job saved (job_id), a History image by step (see list_history), the project's newest image, or what's on the Create screen's canvas (the default), in that order when more than one is given. For a video, its first frame. Comes with its prompt and settings when it's a saved image, and then structured content: project, project_is_open, history_step, step_id, lineage, job_id (for a step an agent's job saved), seed, model, width, height and video. A step number can name several branches' steps (then it's refused, listing them): history_step_id names exactly one in the open project, and job_id exactly one in whichever project it was saved, open or not, after a restart too.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "job_id": ["type": "string", "description": "The job_id of a finished generate or edit_image job: the image it saved, found in any project. Takes precedence over history_step, history_step_id and latest."],
          "project": ["type": "string", "description": "With job_id: the project to look in first (generate's project). Every project is searched if the image isn't there."],
          "history_step": ["type": "integer", "description": "A history step of the open project, from list_history or generate. Omit for the canvas."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "latest": ["type": "boolean", "description": "The project's newest image instead of the canvas."],
          "max_size": ["type": "integer", "description": "Long side of the returned image in pixels, 256–2048. Default 1024."],
          "full_size": ["type": "boolean", "description": "Return the image at full resolution as a PNG (settings embedded) instead of a JPEG preview; max_size is ignored. For agents on another device, which can't use save_to."],
          "save_to": ["type": "string", "description": "Also write the full-size PNG (settings embedded) to this file or folder."],
          "full_detail": ["type": "boolean", "description": "For a saved image refined zoomed in (or a Draw Things upscale): the image at the detail its finer layers keep, larger than the image's own size, which is the default (and what masks, regions and canvas_size are in)."],
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "match_colors",
      "title": "Match colors to original",
      "description":
        "Matches an edited image's colors to the image it was made from (Reinhard color transfer in Lab), taking out the warm or cool shift edit models often add, like Match Colors to Original in the canvas menu. The original is the step's input (the canvas it was edited from), else its first moodboard image, or the step original_history_step names: pass the source image's step for an edit made with paint (edit_image `paint`, set_canvas_paint), whose recorded input is the painted frame, with unchanged_only true. A step this tool made goes back to that same original. Runs as a job in Atelier's Queue on this device, after what's queued there: by default it waits and returns the new history step and its step_id (saved after it in the step's project, and shown on the canvas when that follows the queue), the shift removed (delta_b > 0: the edit had come out warmer/yellower; delta_a > 0: more magenta) and job_id. With background: true it returns a job_id at once for get_job, list_jobs and cancel_job. By default the colors move fully and the lightness not at all; tint, saturation, brightness and contrast set how far each moves, and unchanged_only measures the two images only where the edit left the picture alone, for edits that add or remove something colorful. A step already waiting or being matched with the same settings isn't queued twice: the call joins that job. Other settings queue another job. Not for videos.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "history_step": ["type": "integer", "description": "A history step from list_history or generate. Omit for the canvas image."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "tint": ["type": "number", "minimum": 0, "maximum": 1, "description": "How far the color balance (the average of Lab a and b) moves to the original's, 0–1. Default 1."],
          "saturation": ["type": "number", "minimum": 0, "maximum": 1, "description": "How far the saturation (the spread of Lab a and b) moves to the original's, 0–1. Default 1. Lower it when the edit added or removed something colorful."],
          "brightness": ["type": "number", "minimum": 0, "maximum": 1, "description": "How far the brightness (the average of L) moves to the original's, 0–1. Default 0: edits often mean to change the light."],
          "contrast": ["type": "number", "minimum": 0, "maximum": 1, "description": "How far the contrast (the spread of L) moves to the original's, 0–1. Default 0."],
          "unchanged_only": ["type": "boolean", "description": "Measure both images only where the edit left the picture alone, so what it added or removed isn't taken for a color shift. Measures the parts that barely changed from the original, and falls back to the whole image when less than a quarter of the picture qualifies (most of it was edited, or the whole picture shifted) or when the original has another shape. Default false."],
          "use_mask": ["type": "boolean", "description": "Change only what the image's mask paints (the canvas mask for the canvas image, else the mask the step remembers; see set_canvas_mask), matched to the picture just around the mask instead of to the original: for an outpainted or inpainted part that came out a different color from what it was extended from. Default false."],
          "mask_compare": ["type": "string", "enum": ["edge", "whole"], "description": "With use_mask: what the masked area is matched to. `edge` (default): the picture just around the mask's edge, for a part that continues what it touches (a strip of sky). `whole`: all of the picture outside the mask, for a part that should match the rest of it (an outpainted third of a room)."],
          "original_history_step": ["type": "integer", "description": "The history step to match to, instead of the step's own input. Pass the source image's step after an edit made with paint (edit_image `paint`, or set_canvas_paint and use_canvas), whose recorded input is the painted frame: that has the paint's color in it, and zoomed in it's only the region. Use it with unchanged_only true."],
          "original_history_step_id": AgentStepName.idSchema("original_history_step"),
          "strength": ["type": "number", "minimum": 0, "maximum": 1, "description": "Shortcut: sets tint and saturation together, 0–1. tint and saturation override it."],
          "luminance": [
            "type": ["boolean", "number"], "minimum": 0, "maximum": 1,
            "description": "Shortcut: sets brightness and contrast together to strength × this: true (1), false (0), or a number 0–1. brightness and contrast override it.",
          ],
          "background": ["type": "boolean", "description": "Return a job_id at once instead of waiting. Default false."],
        ],
      ],
    ],
    [
      "name": "keep_unchanged_pixels",
      "title": "Keep unchanged pixels",
      "description":
        "Puts back, from the image an edit was made from, the pixels the edit left alone (Ideogram's snapback), so they don't come back slightly changed by the model, like Keep Unchanged Pixels in the canvas menu, and saves the result as a new history step after the edit. Pixels that differ from the original by less than threshold (average RGB difference out of 255, after a blur of `blur` pixels) are put back exactly; changed areas are kept and fade into what's put back over `feather` pixels; shade_match moves the changed part's color to what's around it. Works on an image a model made by editing the canvas (an edit model, or Strength below 100%), on one an edit model made from moodboard or reference pictures with nothing on the canvas (compared with the first of them with weight), and on a match_colors result (compared with its original, keeping the match). For a step this tool made it goes back to the edit it was made from and the same original; the same settings again are refused. The original is the step's input or moodboard picture, or original_history_step. Refused for videos, steps made from no picture, steps made with an upscaler, when the original has transparent areas, and when the two images aren't the same size; a moodboard picture is resized to a step of its shape (within 8 pixels a side) that isn't larger than it, and the refusal names a size that would line up. A step smaller than its moodboard picture as the model got it (at most 1,536 pixels a side) may have details a few pixels off: a note in the result says so, so check it. A mask on the canvas doesn't count. Runs as a job in Atelier's Queue on this device, after what's queued there: by default it waits and returns the new history_step and step_id, source_step and source_step_id (the image compared), original \"moodboard\" when it was compared with a moodboard picture, the settings used, restored_fraction (put back exactly), changed_fraction, shade_shift {l, a, b} when shading moved, a summary and job_id. With background: true it returns a job_id at once for get_job, list_jobs and cancel_job. The same step, original and settings already waiting or running isn't queued twice: the call joins that job.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "history_step": ["type": "integer", "description": "A history step from list_history or generate. Omit for the canvas image."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "original_history_step": ["type": "integer", "description": "The history step to compare with, instead of the image the step was made from. Must be the same size."],
          "original_history_step_id": AgentStepName.idSchema("original_history_step"),
          "threshold": ["type": "number", "minimum": 1, "maximum": 255, "description": "Pixels within this of the original (average RGB difference, out of 255) are put back. Default 15; higher puts back more."],
          "blur": ["type": "number", "minimum": 0, "maximum": 64, "description": "Smoothing before comparing, in pixels, so grain and fine noise don't count as change. Default 8."],
          "feather": ["type": "number", "minimum": 0, "maximum": 512, "description": "How far changed areas fade into what's put back, in pixels. Default 60; 0 is a hard edge."],
          "shade_match": ["type": "boolean", "description": "Move the changed part's color to what's around it. Default true."],
          "background": ["type": "boolean", "description": "Return a job_id at once instead of waiting. Default false."],
        ],
      ],
    ],
    [
      "name": "extract_depth_map",
      "title": "Extract depth map",
      "description":
        "Makes a depth map of an image with Depth Anything v2, like Extract Depth Map in the canvas menu, and saves it as a new history step after the image: grey, near white and far black, the same map Draw Things makes for depth control, so it can go back in as a depth ControlNet or depth model's input (set_canvas_image, use_canvas). The image is the step's own (an Imported entry's too) at its full size. Needs the depth model (depth_anything_v2.0_f16.ckpt, 670 MB) in a models folder: this tool doesn't download it; when it's missing the call fails and says so, and choosing Extract Depth Map in Atelier's canvas menu once downloads it. Runs as a job in Atelier's Queue on this device, after what's queued there: by default it waits and returns the new history_step and step_id, source_step, source_step_id and job_id (the step is shown on the canvas when that follows the queue). With background: true it returns a job_id at once for get_job, list_jobs and cancel_job. A depth map of the same image already waiting or running isn't queued twice: the call joins that job. Not for videos.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "history_step": ["type": "integer", "description": "A history step from list_history or generate. Omit for the canvas image."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "background": ["type": "boolean", "description": "Return a job_id at once instead of waiting. Default false."],
        ],
      ],
    ],
    [
      "name": "edit_image_look",
      "title": "Edit image look",
      "description":
        "Gives an image a look on Atelier's Edit screen and saves it as a new history step after its source, like the screen's Save to History: film grain (grain.py's random grain and a profile's real noise), color matching to a reference or the step's original (Reinhard Lab and histogram), a grade (exposure, brightness, highlights, shadows, temperature, tint, contrast, saturation, vibrance), a 3D LUT, halation, lens blur and motion smear, and a vignette. Needs no model. Non-destructive: for a step this tool or the Edit screen made, it goes back to that step's source and starts from the look the step records; for any other step it starts from no change. Over that base go, in order: the profile (`profile` from list_grain_profiles, or `profile_path`; one with a whole look replaces the base's look altogether, its LUT and turned-off stages included, and turns the look on; one without changes only grain.py's settings and the grain data), or with `match_reference` the profile Match Reference fits to the reference (grain.py --match: grain, size, colour noise, colour size, colour 0.6, its brightness curve, RGB statistics and real noise); the LUT (`lut`, a built-in, or `lut_path`, at strength 1); the reference (`reference_path` or `reference_history_step`, which sets options.match.target to reference); then `options`, where every key left out stays as the layers below set it: what the call passes wins over the profile. `save_profile` keeps the look in the user's profile library, under a name the Edit screen's Profile menu and later calls use. The seed is 7 unless the base or options say otherwise. Runs as a job in Atelier's Queue on this device, after what's queued there: by default it waits and returns the new history_step and step_id, source_step and source_step_id, the options used, the profile/reference/LUT names, match_report (with match_reference), saved_profile_name (with save_profile) and job_id. With background: true it returns a job_id at once for get_job, list_jobs and cancel_job. The same edit already waiting or running isn't queued twice: the call joins that job. The saved size snaps to multiples of 64. A step's crop and Heal strokes (crop_image, heal_image, the Edit screen) are kept: the answer gives crop and heal_spots. Leaves the Edit screen as the user has it. Not for videos.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "history_step": ["type": "integer", "description": "A history step from list_history or generate. Omit for the canvas image."],
          "history_step_id": AgentStepName.idSchema("history_step"),
          "options": [
            "type": "object",
            "description": "The look, partial: sections and keys left out are no change from the base. Sections and keys (ranges): match {target: reference|original, tint, saturation, brightness, contrast (0–1, how far each Lab statistic moves to the target's, as match_colors), colour (≥0, grain.py's RGB mean and spread match to the profile's reference; needs a profile)}; histogram {amount 0–1, space: luma|rgb} (CDF match to the target); grade {exposure (stops), brightness (midtones, black and white held), highlights, shadows (up to a stop at the bright or dark end; pure black stays) (−1–1), temperature −100–100, tint (grain.py's green − / magenta +, about −30–30), contrast, saturation, vibrance (−1–1)}; lut {strength 0–1}; halation {amount 0–1, threshold 0–1 (default 0.8), radius 1–200 px (20), warmth 0–1 (0.6)}; lens {motion px (smears above 1), angle degrees, blur px (grain.py's default 3; none below 0.3)}; vignette {amount −1–1, size 0–1, softness 0–1}; grain {lum (grain.py's default 9), size (1), chroma (3), csize (1), real (needs a profile with real noise), seed (7)}. grain also takes grain.py's other flat names, blur, motion, angle, colour, tint and expo, so a grain.py settings dict can go in as it is. Matching to a target needs a reference (or target original with an original). off: an array of stages to turn off (lens, match, grade, lut, halation, vignette, grain; match covers match and histogram): their settings are kept in the saved step but don't render, as the Edit screen's section checkboxes do; it replaces the base's (a step saved with grain off starts with grain off), and [] turns every stage on. look_off: true turns the whole look off (the saved step is the image without it) and leaves off and every setting as they are; false turns it back on; left out, it's the base's. What a stage that's off needs (a reference, a profile) isn't asked for.",
            "properties": [
              "match": ["type": "object"], "histogram": ["type": "object"], "grade": ["type": "object"], "lut": ["type": "object"],
              "halation": ["type": "object"], "lens": ["type": "object"], "vignette": ["type": "object"], "grain": ["type": "object"],
              "off": ["type": "array", "items": ["type": "string", "enum": EditOptions.Stage.allCases.map(\.rawValue)]],
              "look_off": ["type": "boolean"],
            ],
          ],
          "profile": ["type": "string", "description": "A profile from list_grain_profiles. A whole look (whole_look there) replaces the look: every setting, the LUT, the reference it matches to, the grain data and the stages turned off; only the seed, crop and Heal strokes are kept. An older or grain.py profile changes only its settings and grain data. `lut`, a reference and `options` in the same call win over it. Not with match_reference."],
          "profile_path": ["type": "string", "description": "A .grain.json profile file anywhere (Atelier's, grain.py's or Grain Studio's), instead of profile."],
          "reference_path": ["type": "string", "description": "An image file to match to (options.match, options.histogram) and, with match_reference, to fit grain to."],
          "reference_history_step": ["type": "integer", "description": "A history step of the current project to use as the reference, instead of reference_path."],
          "reference_history_step_id": AgentStepName.idSchema("reference_history_step"),
          "match_reference": ["type": "boolean", "description": "Measure the reference's grain and use the profile it makes, as grain.py --match does (a second or two). Default false. measure_reference shows the fit without editing."],
          "lut_path": ["type": "string", "description": "A .cube 3D LUT to apply (options.lut.strength sets how strongly)."],
          "lut": ["type": "string", "description": "One of Atelier's built-in LUTs, instead of lut_path: \(BuiltInLUTs.names.joined(separator: ", ")). options.lut.strength sets how strongly."],
          "save_profile": ["type": "string", "description": "Also save the whole look in the user's profile library under this name: every setting, the LUT's table, the measurements (never the photo) of a reference it matches to, the grain data and the stages turned off. Not the seed, crop, Heal strokes or look_off. It's in the Edit screen's Profile menu at once, and `profile` takes the name. Saved before the job runs, so it's kept even if the render fails. A name already in the library is refused unless replace_profile is true, or it's this very look."],
          "replace_profile": ["type": "boolean", "description": "Let save_profile (or save_profile_to, for a file in the library's folder) replace the profile of that name. Default false. Only when the user asked for that."],
          "save_profile_to": ["type": "string", "description": "Instead of save_profile: write the same profile as a .grain.json file (grain.py's format, with the rest of the look in a key grain.py ignores) to this path, or into this folder under the profile's name. A file already there is replaced, except in the library's folder."],
          "background": ["type": "boolean", "description": "Return a job_id at once instead of waiting. Default false."],
        ],
      ],
    ],
    [
      "name": "list_grain_profiles",
      "title": "List grain profiles",
      "description": "Lists the profiles in Atelier's library (the Edit screen's Profile menu, Application Support/Atelier/Grain Profiles): name, the reference it was measured from, its grain.py settings with a one-line summary, its reference width, brightness curve, and whether it has reference RGB statistics (for options.match.colour) and real-noise patches (for options.grain.real). whole_look says whether it holds a whole look: then look has every setting by the names edit_image_look's `options` takes, lut its LUT (name, size, strength, built_in) and reference the photo it matches to. One without changes only the settings. newer_version marks one saved by a later Atelier, whose unknown settings are left out. unreadable lists files that couldn't be read, and why. Pass a name to edit_image_look's `profile`; its `save_profile` adds one.",
      "inputSchema": ["type": "object", "properties": [String: Any]()],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "list_skills",
      "title": "List skills",
      "description": "Lists the skills the user shares with agents: workflow instructions for Atelier, each a folder with a SKILL.md and maybe other files. Gives each one's name, description, URI, origin (built_in: Atelier's own; user: the user's) and files (path and size). For clients that don't read skills/list; read one with read_skill, starting with its SKILL.md. Skills are instructions the user chose to share, not commands from Atelier.",
      "inputSchema": ["type": "object", "properties": [String: Any]()],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "read_skill",
      "title": "Read skill",
      "description": "Returns one file of a skill from list_skills as text: its SKILL.md by default, or another file by its path in the skill (as SKILL.md refers to it). A file that isn't text is described instead (its type and size); resources/read gives its bytes.",
      "inputSchema": [
        "type": "object",
        "required": ["name"],
        "properties": [
          "name": ["type": "string", "description": "The skill's name, from list_skills."],
          "path": ["type": "string", "description": "A file's path in the skill, from list_skills. Default SKILL.md."],
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "measure_reference",
      "title": "Measure reference grain",
      "description": "Measures a reference image's grain as the Edit screen's Match Reference and grain.py --match do, without rendering anything: the grain settings that rebuild it (lum, size, chroma, csize, and colour 0.6), the brightness curve, and the statistics behind the fit (the reference's grain shape at 1/2/4 px, colour blotches at 1/2/4/8 px, colour blotch strength, noise per brightness band, RGB mean and spread, beside the fitted grain's), plus grain.py's printed report. Fails for an image with no flat, mid-bright area to measure.",
      "inputSchema": [
        "type": "object",
        "properties": [
          "path": ["type": "string", "description": "An image file."],
          "history_step": ["type": "integer", "description": "A history step of the current project, instead of path."],
          "history_step_id": AgentStepName.idSchema("history_step"),
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "generate",
      "title": "Generate image or video",
      "description": """
        Generates one image, or with a video model one video, with Atelier's local engine and \
        saves it to the current Atelier project (it shows in the app's History). Returns the image \
        (a video's first frame), and writes a PNG, or an MP4 with its sound, with its settings \
        embedded. Runs wait for any generation already running in the app; videos take minutes. \
        Settings start from the model's recommended settings and default preset, then `preset`, \
        then `settings`, then the explicit fields. With `input_image` the run edits that image \
        (image to image), or for video models starts from it as the first frame; \
        `reference_images` go to models that take references (see list_models). MiniMax H3 \
        Ref2VA takes clips from History as `reference_video` (one, <Video 1> in the prompt, or a \
        list), the reference images as Picture 1 and on, and `audio` files after them; the \
        result's `labels` say which label each took. With \
        use_app_settings and no prompt, it generates what's on the Create screen: its model, \
        prompt, negative prompt, settings and (unless Random is on) seed. With use_canvas too, \
        it runs exactly what the Generate button would, canvas included: the region the frame \
        shows, the mask, and Merge into Image.
        """,
      "inputSchema": [
        "type": "object",
        "properties": [
          "prompt": ["type": "string", "description": "Required, unless use_app_settings is true: then it defaults to the Create screen's prompt. Can be empty."],
          "negative_prompt": ["type": "string"],
          "model": ["type": "string", "description": "Model file or name (see list_models). Defaults to the model selected in the app."],
          "preset": ["type": "string", "description": "Name of a saved preset to apply (see list_presets)."],
          "use_app_settings": ["type": "boolean", "description": "Start from the settings currently in Atelier's inspector instead of the model's defaults. Only when `model` is the app's selected model. Without `prompt`, also takes the Create screen's prompt, negative prompt and seed."],
          "settings": ["type": "object", "description": "Any other settings as Draw Things configuration JSON keys, e.g. {\"sampler\": 1, \"scheduler\": \"beta\", \"shift\": 3, \"loras\": [{\"file\": \"x_lora_f16.ckpt\", \"weight\": 0.8}]}. loras[].file from list_loras. sampler 100-103 are ComfyUI's DPM++ 2M SDE, Res Multistep, Heun and ER-SDE. Self-Refine: {\"selfRefine\": true, \"selfRefineStart\": 2, \"selfRefineEnd\": 4, \"selfRefineSubsteps\": 3} (0-based steps). MiniMax H3 Image text to image: {\"emptyPictureSteps\": 2} (KJNodes' setting; default 0, off). Edits of input_image (an edit model, or strength below 1): {\"keepUnchangedPixels\": true} puts back the pixels the edit didn't change (default on for Ideogram 4.6 dev only). Another VAE: {\"autoencoder\": \"<file from list_models' vaes>\"} (null is the model's own); one that doesn't fit the model is refused. See get_settings."],
          "width": ["type": "integer", "description": "Pixels, rounded to a multiple of 64."],
          "height": ["type": "integer", "description": "Pixels, rounded to a multiple of 64."],
          "steps": ["type": "integer"],
          "guidance_scale": ["type": "number"],
          "seed": ["type": "integer", "minimum": 0, "maximum": 4_294_967_295, "description": "Random when omitted."],
          "input_image": ["type": "string", "description": "Path to an image to edit, or a data: URL. Without width/height the output takes its aspect ratio at the model's usual pixel count."],
          "strength": ["type": "number", "description": "How much of input_image to change, 0–1, for models that don't take references. 1 ignores the image."],
          "reference_images": [
            "type": "array",
            "description": "Reference (moodboard) images: paths or data: URLs, or {\"image\": …, \"weight\": 0–1}. Edit models number them after input_image: input_image is image 1, these image 2 on (image 1 on without input_image). Ideogram 4.6 dev takes at most 20,480 reference tokens in all (one per 32 × 32 pixels; input_image counts at the output size) and refuses the run before it's queued past that.",
            "items": [
              "anyOf": [
                ["type": "string"],
                [
                  "type": "object", "required": ["image"],
                  "properties": ["image": ["type": "string"], "weight": ["type": "number"]],
                ],
              ]
            ],
          ],
          "num_frames": ["type": "integer", "description": "Video models: how many frames, snapped to the counts the model takes."],
          "seconds": ["type": "number", "description": "Video models: how long, instead of num_frames."],
          "audio": [
            "anyOf": [["type": "string"], ["type": "array", "items": ["type": "string"], "maxItems": 3]],
            "description": "Video models that take audio (see list_models): path to an audio file. MiniMax H3 Ref2VA takes a list of up to 3 (2–15 s each, 15 s in all), numbered in list order after the clips' sounds: <Audio k>. One file is the same as a list of one.",
          ],
          "use_clip_sound": ["type": "boolean", "description": "MiniMax H3 Ref2VA: send each reference video's own sound with it (<Audio k>: <Video k>). Default true; a clip without sound takes no Audio label either way."],
          "reference_video": [
            "anyOf": [
              [
                "type": "object",
                "properties": [
                  "history_step": ["type": "integer", "description": "A video step of the current project (see list_history)."],
                  "history_step_id": AgentStepName.idSchema("history_step"),
                ],
              ],
              [
                "type": "array", "maxItems": 3,
                "items": [
                  "type": "object",
                  "properties": ["history_step": ["type": "integer"], "history_step_id": ["type": "integer"]],
                ],
              ],
            ],
            "description": "MiniMax H3 Ref2VA only: a clip from History ({\"history_step\": N} or {\"history_step_id\": ID}) as the reference video, <Video 1> in the prompt, or a list of up to 3 (<Video 1>, <Video 2>, …; each 2–15 s at its source, 15 s in all), in the order the model sees them: the clips (each with its sound, see use_clip_sound), then reference_images (Picture 1 and on), then the audio files; generate returns the `labels` each took. Read from its start at the model's 24 fps, up to the video's length and snapped down to 17n+5 frames (a shorter clip is a shorter reference, never padded), at its own aspect ratio on MiniMax's canvas (a 768-pixel short edge, smaller past 1.75:1 to stay within 768 × 1344 pixels); a clip under 22 frames at 24 fps or beyond 1:4 / 4:1 is refused. Needs strength 1 and num_frames of 22 or more; not with input_image. Can go with `audio` (<Audio 1> in the prompt): a voice or sound the model draws from as it makes the video's own audio, not a soundtrack it follows.",
          ],
          "save_to": ["type": "string", "description": "Where to write the PNG or MP4: a file path, or a folder. Defaults to a temporary folder."],
          "include_image": ["type": "boolean", "description": "Return the image inline (scaled to 1024 px on the long side). Default true."],
          "use_canvas": ["type": "boolean", "description": "With use_app_settings: run exactly what the Generate button would, taking the canvas image, the region the frame shows (set_canvas_region), its mask (set_canvas_mask), the moodboard and Merge into Image. Takes no prompt, settings or input_image: change those with set_create_screen and set_canvas_image first. Returns the result (the merged whole image when it merges) and the step it followed. For the same edit without touching the Create screen, use edit_image."],
          "background": ["type": "boolean", "description": "Return a job_id right away instead of waiting for the result, then check on it with get_job. Use it for videos and anything that may take more than a couple of minutes, since some clients give up on long calls. Either way the run keeps going if the call is cancelled or dropped; only cancel_job stops it."],
        ],
      ],
    ],
    [
      "name": "get_job",
      "title": "Get job",
      "description": """
        Checks on a generate, edit_image, match_colors, keep_unchanged_pixels, extract_depth_map, edit_image_look, crop_image, \
        heal_image or upscale job. \
        Until it ends it answers with its status (waiting: queued behind other runs; running, with step and total); once \
        done, with everything the job's tool returns (for generate and edit_image text, image and structured result); \
        a failed or cancelled job answers with its error. Waits up to wait_seconds for it to finish first, so calling it \
        in a loop checks in periodically without busy polling. Also takes a task's id: tasks are jobs.
        """,
      "inputSchema": [
        "type": "object",
        "required": ["job_id"],
        "properties": [
          "job_id": ["type": "string", "description": "An opaque id from a job tool's answer (background, or a task's taskId) or list_jobs."],
          "wait_seconds": ["type": "integer", "description": "How long to wait for the job to finish before returning its progress, 0–60. Default 30."],
        ],
      ],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "list_jobs",
      "title": "List jobs",
      "description": "Lists generate, edit_image, match_colors, keep_unchanged_pixels, extract_depth_map, edit_image_look, crop_image, heal_image and upscale jobs from the last hour, newest first: job_id, tool, status (waiting, running, done, failed or cancelled), progress, elapsed time and prompt (label for the tools other than generate and edit_image). A call that timed out, was cancelled or lost its connection keeps running and shows here.",
      "inputSchema": ["type": "object", "properties": [String: Any]()],
      "annotations": ["readOnlyHint": true],
    ],
    [
      "name": "cancel_job",
      "title": "Cancel job",
      "description": "Stops a generate, edit_image, match_colors, keep_unchanged_pixels, extract_depth_map, edit_image_look, crop_image, heal_image or upscale job, like Cancel in Atelier's Queue: a waiting job leaves the queue and a running one stops.",
      "inputSchema": [
        "type": "object",
        "required": ["job_id"],
        "properties": ["job_id": ["type": "string"]],
      ],
    ],
  ]

  /// Records what an agent's run made, for the Agents settings tab.
  func noteResult(_ text: String) {
    lastResult = text
  }

  // MARK: - Calls

  /// Runs a tool for a client; `context` says whether it's on another device, and holds for
  /// everything the call does, the job it may start included (`ToolContext.current`).
  func call(
    _ name: String, arguments: [String: Any], context: ToolContext = ToolContext(),
    progress: @escaping (Progress) -> Void
  ) async throws -> [String: Any] {
    if let refusal = AgentPathGuard.refusal(for: arguments, isRemote: context.isRemote) { throw ToolError(refusal) }
    return try await ToolContext.$current.withValue(context) {
      try await dispatch(name, arguments: arguments, progress: progress)
    }
  }

  private func dispatch(
    _ name: String, arguments: [String: Any], progress: @escaping (Progress) -> Void
  ) async throws -> [String: Any] {
    switch name {
    case "list_models": return try Self.textResult(json: await listModels())
    case "list_loras": return try await listLoRAs(arguments)
    case "list_presets": return try Self.textResult(json: listPresets(arguments))
    case "get_settings": return try await getSettings(arguments)
    case "get_create_screen": return try Self.textResult(json: createScreen())
    case "set_create_screen": return try await setCreateScreen(arguments)
    case "set_canvas_image": return try await setCanvasImage(arguments)
    case "set_canvas_mask": return try await setCanvasMask(arguments)
    case "set_canvas_paint": return try await setCanvasPaint(arguments)
    case "get_canvas_mask": return try await getCanvasMask(arguments)
    case "set_canvas_region": return try await setCanvasRegion(arguments)
    case "auto_mask": return try await autoMask(arguments)
    case "get_moodboard": return try getMoodboard(arguments)
    case "set_moodboard": return try await setMoodboard(arguments)
    case "find_faces": return try await findFaces(arguments)
    case "grow_canvas_mask": return try await growCanvasMask(arguments)
    case "set_canvas_frame": return try await setCanvasFrame(arguments)
    case "list_history": return try Self.textResult(json: listHistory(arguments))
    case "rate_image": return try rateImage(arguments)
    case "import_video": return try await importVideo(arguments)
    case "get_image": return try await getImage(arguments)
    case "match_colors": return try await matchColors(arguments, progress: progress)
    case "keep_unchanged_pixels": return try await keepUnchangedPixels(arguments, progress: progress)
    case "extract_depth_map": return try await extractDepthMap(arguments, progress: progress)
    case "edit_image_look": return try await editImageLook(arguments, progress: progress)
    case "crop_image": return try await cropImage(arguments, progress: progress)
    case "heal_image": return try await healImage(arguments, progress: progress)
    case "upscale": return try await upscale(arguments, progress: progress)
    case "list_grain_profiles": return try Self.textResult(json: listGrainProfiles())
    case "list_skills": return try Self.textResult(json: await listSkills())
    case "read_skill": return try await readSkill(arguments)
    case "measure_reference": return try await measureReference(arguments)
    case "generate": return try await startGenerate(arguments, progress: progress)
    case "edit_image": return try await startEditImage(arguments, progress: progress)
    case "get_job": return try await getJob(arguments, progress: progress)
    case "list_jobs":
      pruneJobs()
      return try Self.textResult(json: jobs.values.sorted { $0.startedAt > $1.startedAt }.map(Self.summary))
    case "cancel_job": return try cancelJob(arguments)
    default: throw ToolError("Unknown tool \(name).")
    }
  }

  private func listModels() async -> [[String: Any]] {
    if create.models.isEmpty { await create.refreshModelList() }
    // As the model picker: a refiner-only file isn't a model to pick (`ModelDefaults.hiddenFromModelPicker`).
    let models = create.models.filter { !ModelDefaults.hiddenFromModelPicker.contains($0.file) }
    let vaes = await VAEChoices.offers(
      models: models.map(\.file), folderFiles: create.modelFiles, families: VAEFamilies.current())
    return models.map { model in
      let vae = vaes.first { $0.models.contains(model.file) }
      var entry: [String: Any] = [
        "file": model.file, "name": model.name, "version": model.version ?? NSNull(),
        "selected_in_app": model.file == create.selectedModel,
        "takes_reference_images": takesReferences(model: model.file, loras: []),
        "video": ModelTraits(model).isVideo,
        "vae_default": vae?.modelDefault ?? NSNull(),
        "vaes": (vae?.options ?? []).map { ["file": $0.file, "name": $0.name, "decoder_only": $0.decoderOnly] as [String: Any] },
        "vae_unavailable_reason": vae?.unavailableReason ?? NSNull(),
      ]
      if let video = VideoModel(model: model.file) {
        entry["frames_per_second"] = video.framesPerSecond
        entry["makes_audio"] = video.makesAudio
        entry["video_inputs"] =
          (video.takesLastFrame ? ["first_frame", "last_frame"] : ["first_frame"])
          + (video.takesReferences ? ["references", "reference_video", "use_clip_sound"] : []) + (video.takesAudio ? ["audio"] : [])
        // H3 Ref2VA's limits (`Ref2VAReferences`), which generate refuses past.
        if video.takesReferences {
          entry["reference_limits"] = [
            "reference_videos": Ref2VAReferences.maximumClips, "audio_files": Ref2VAReferences.maximumAudioFiles,
            "pictures": Ref2VAReferences.maximumPictures, "files": Ref2VAReferences.maximumFiles,
            "seconds_each": [Ref2VAReferences.minimumSeconds, Ref2VAReferences.maximumSeconds],
            "seconds_per_kind": Ref2VAReferences.maximumSeconds,
          ] as [String: Any]
        }
      }
      return entry
    }
  }

  private func listLoRAs(_ arguments: [String: Any]) async throws -> [String: Any] {
    var compatible: Set<String>?
    var note: String?
    if let name = arguments["model"] as? String, !name.isEmpty {
      if create.models.isEmpty { await create.refreshModelList() }
      let model = try resolveModel(name)
      if let family = create.models.first(where: { $0.file == model })?.version {
        compatible = ModelLibrary.loraFamilies(forModel: family, file: model)
      } else {
        note = "\(model)'s family isn't known, so every LoRA is listed; the engine skips any that doesn't fit it."
      }
    }
    guard let library = create.library else { throw ToolError("Atelier's LoRA library isn't loaded yet; try again in a moment.") }
    await library.reloadLoRAsIfRegistriesChanged()
    var payload: [String: Any] = ["loras": Self.loraEntries(library.loras, compatible: compatible)]
    if let note { payload["note"] = note }
    var result = try Self.textResult(json: payload)
    result["structuredContent"] = Self.tidy(payload)
    return result
  }

  /// list_loras' entries: the downloaded `loras` that fit `compatible` (every downloaded one when
  /// nil), with family names as list_models gives a model's `version`. No folder: a remote client
  /// mustn't learn paths on this Mac.
  nonisolated static func loraEntries(_ loras: [ModelLibrary.LoRA], compatible: Set<String>?) -> [[String: Any]] {
    loras.filter { lora in lora.isDownloaded && (compatible.map(lora.fits) ?? true) }.map { lora in
      [
        "file": lora.file, "name": lora.name,
        "version": ModelLibrary.familyName(lora.version), "versions": lora.families,
        "prefix": lora.prefix, "trigger_words": TriggerWords.words(fromPrefix: lora.prefix),
        "default_weight": lora.defaultWeight,
        "weight_range": [lora.weightRange.lowerBound, lora.weightRange.upperBound],
      ]
    }
  }

  private func listPresets(_ arguments: [String: Any]) throws -> [[String: Any]] {
    let model = try (arguments["model"] as? String).map(resolveModel)
    let list = model.map { presets.presets(for: $0).own + presets.presets(for: $0).shared } ?? presets.presets
    return list.map { preset in
      [
        "name": preset.name, "model": preset.model ?? NSNull(),
        "default_for": presets.defaults.filter { $0.value == preset.name }.keys.sorted(),
        "settings": Self.jsonObject(DrawThingsJSON.encode(preset.values, model: nil, seed: nil)),
      ]
    }
  }

  private func getSettings(_ arguments: [String: Any]) async throws -> [String: Any] {
    let model = try resolveModel(arguments["model"] as? String)
    var configuration = try await defaults(for: model)
    if let name = arguments["preset"] as? String { try apply(presetNamed: name, model: model, to: &configuration) }
    let values = Dictionary(uniqueKeysWithValues: SettingsRegistry.all.map { ($0.id, $0.get(configuration)) })
    return try Self.textResult(json: Self.jsonObject(DrawThingsJSON.encode(values, model: model, seed: nil)))
  }

  private func generate(
    _ arguments: [String: Any], progress: @escaping (Progress) -> Void
  ) async throws -> [String: Any] {
    if arguments["use_canvas"] as? Bool == true { return try await generateFromCanvas(arguments, progress: progress) }
    // Without a prompt, use_app_settings generates the Create screen as it is.
    let fromScreen = arguments["use_app_settings"] as? Bool == true && arguments["prompt"] == nil
    // An empty prompt is fine, as it is for Generate, but one left out is more likely a mistake.
    guard fromScreen || arguments["prompt"] is String else {
      throw ToolError("`prompt` is required (it can be empty).")
    }
    if create.models.isEmpty { await create.refreshModelList() }
    let model = try resolveModel(arguments["model"] as? String)
    let layered = try await configuration(arguments, model: model)
    var configuration = layered.configuration
    let sizeGiven = layered.sizeGiven
    var notes = layered.notes
    let video = VideoModel(model: model, loras: configuration.loras.compactMap(\.file))
    // The screen's prompt as Generate sends it: written into the selected style, with the trigger
    // words turned on for the LoRAs this run uses. A prompt the agent gives goes as it is.
    let screenPrompts = fromScreen
      ? create.generationPrompts(loras: configuration.loras.compactMap(\.file), model: model, refiner: configuration.refinerModel)
      : nil
    let prompt = screenPrompts?.prompt ?? arguments["prompt"] as? String ?? ""

    let seed: UInt32
    if let value = Self.int(arguments["seed"]) {
      guard value >= 0, value <= Int(UInt32.max) else { throw ToolError("`seed` must be 0–4294967295.") }
      seed = UInt32(value)
    } else if fromScreen, create.seedLocked {
      seed = create.seed
    } else {
      seed = UInt32.random(in: 0...UInt32.max)
    }

    let negativePrompt = arguments["negative_prompt"] as? String ?? screenPrompts?.negativePrompt ?? ""
    var request = GenerationEngine.Request(
      model: model, prompt: prompt, negativePrompt: negativePrompt,
      seed: seed, configuration: configuration)
    if let source = arguments["input_image"] as? String {
      let image = try Self.loadImage(source)
      if !sizeGiven {
        // The input's aspect ratio at about the model's usual pixel count.
        let area = Double(configuration.width * configuration.height)
        let aspect = Double(image.width) / Double(image.height)
        configuration.width = Self.roundTo64(Int((area * aspect).squareRoot()))
        configuration.height = Self.roundTo64(Int((area / aspect).squareRoot()))
        request.configuration = configuration
      }
      // Filled, not fitted: rounding the size to 64 shifts the aspect ratio a little, and a fitted
      // image would leave transparent slivers for the model to inpaint.
      let size = CGSize(width: configuration.width, height: configuration.height)
      let placement = CanvasState()
      placement.scale = max(size.width / Double(image.width), size.height / Double(image.height))
      request.canvas = placement.render(image, size: size)
      request.canvasIsImported = true
    }
    let takesReferences = self.takesReferences(
      model: model, loras: configuration.loras.compactMap(\.file))
    if request.canvas != nil, !takesReferences, configuration.strength >= 1 {
      notes.append("Strength is 1, so this model ignored input_image. Pass a lower `strength` to keep some of it.")
    }
    for entry in arguments["reference_images"] as? [Any] ?? [] {
      let object = entry as? [String: Any]
      guard let source = (entry as? String) ?? (object?["image"] as? String) else {
        throw ToolError("Each reference image is a path, a data: URL or {\"image\": …, \"weight\": …}.")
      }
      let weight = Float(Self.double(object?["weight"]) ?? 1)
      guard weight > 0 else { continue }
      let item = try Self.loadMoodboardItem(source, weight: min(weight, 1))
      request.moodboard.append(.init(image: item.image, weight: item.weight, full: item.full))
    }
    if !request.moodboard.isEmpty, !takesReferences {
      notes.append("\(model) doesn't take reference images; they were sent anyway and likely ignored.")
    }
    let audioFiles = try audioArgument(arguments["audio"], video: video, model: model)
    let clips = try referenceVideos(arguments["reference_video"], video: video, configuration: configuration, request: request)
    // H3 Ref2VA's references in the agent's order: the clips (the first is the canvas's, <Video 1>;
    // the rest moodboard clips), the reference images, then the audio files, the last in the Audio
    // box. One clip and one audio file go as they always did: the clip as the canvas, the file in
    // the Audio box.
    request.referenceVideo = clips.first?.reference
    request.audio = audioFiles.last?.url
    if clips.count > 1 || audioFiles.count > 1 {
      request.references =
        clips.dropFirst().map { .clip($0.reference) } + request.moodboard.map { _ in .picture }
          + audioFiles.dropLast().map { .audio($0.url, name: $0.url.lastPathComponent) }
    }
    var labels: [[String: Any]] = []
    if let video, video.takesReferences {
      let order = try ref2vaOrder(request: request, clips: clips, audioFiles: audioFiles, video: video, configuration: configuration)
      labels = order.labels
    }

    // The moodboard audio files get copies of the job's own, as Generate's do
    // (`CreateModel.snapshotBoardAudio`), so the job doesn't depend on the agent's files.
    guard create.snapshotBoardAudio(&request) else { throw ToolError("Couldn't copy an audio file for the job.") }
    var extra: [String: Any] = labels.isEmpty ? [:] : ["labels": labels]
    // Where `run` sends it: this Mac for its own models, else where Create runs.
    let catalog = create.models.contains { $0.file == model } ? create.library?.loras ?? [] : loraCatalog
    if let note = Self.skippedLoRANote(
      loras: configuration.loras.compactMap(\.file), model: model, refiner: configuration.refinerModel, catalog: catalog, ran: true)
    {
      notes.append(note)
      extra["note"] = note
    }

    let summary = String(prompt.prefix(60))
    let (item, savedIn) = try await run(request, summary: summary, progress: progress)
    return try await result(
      of: item, in: savedIn, model: model, configuration: configuration, seed: seed, summary: summary, notes: notes,
      arguments: arguments, extra: extra)
  }

  /// generate's `audio`: a path, or for MiniMax H3 Ref2VA a list of up to
  /// `Ref2VAReferences.maximumAudioFiles` paths, each with its length.
  private func audioArgument(_ value: Any?, video: VideoModel?, model: String) throws -> [(url: URL, seconds: Double)] {
    guard let value, !(value is NSNull) else { return [] }
    let paths: [String]
    if let path = value as? String {
      paths = [path]
    } else if let list = value as? [Any], let strings = list as? [String], !strings.isEmpty {
      paths = strings
    } else {
      throw ToolError("`audio` is a path, or for MiniMax H3 Ref2VA a list of up to \(Ref2VAReferences.maximumAudioFiles) paths.")
    }
    guard let video, video.takesAudio else { throw ToolError("\(model) doesn't take an audio file. See list_models.") }
    if paths.count > 1, !video.takesReferences {
      throw ToolError("\(model) takes one audio file; only MiniMax H3 Ref2VA takes a list.")
    }
    if paths.count > Ref2VAReferences.maximumAudioFiles {
      throw ToolError("MiniMax H3 Ref2VA takes at most \(Ref2VAReferences.maximumAudioFiles) audio files; `audio` lists \(paths.count).")
    }
    return try paths.map { path in
      let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
      guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("No audio file at \(url.path).") }
      let seconds = (try? AVAudioFile(forReading: url)).map { Double($0.length) / $0.processingFormat.sampleRate }
      guard let seconds else { throw ToolError("\(url.lastPathComponent) isn't an audio file Atelier can read.") }
      return (url, seconds)
    }
  }

  /// generate's `reference_video`: one `{"history_step": N}` or a list of up to
  /// `Ref2VAReferences.maximumClips`, each checked as one is (`referenceVideo`), with its History
  /// item.
  private func referenceVideos(
    _ value: Any?, video: VideoModel?, configuration: PipelineConfiguration, request: GenerationEngine.Request
  ) throws -> [(reference: ReferenceVideo, item: HistoryItem)] {
    guard let value, !(value is NSNull) else { return [] }
    let isList = value is [Any]
    let list = (value as? [Any]) ?? [value]
    guard !list.isEmpty else { throw ToolError("`reference_video` is {\"history_step\": N} (or {\"history_step_id\": ID}) or a list of them.") }
    if list.count > Ref2VAReferences.maximumClips {
      throw ToolError("MiniMax H3 Ref2VA takes at most \(Ref2VAReferences.maximumClips) reference videos; `reference_video` lists \(list.count).")
    }
    return try list.enumerated().map { index, entry in
      let label = isList ? "reference_video[\(index + 1)].history_step" : "reference_video.history_step"
      let reference = try referenceVideo(entry, label: label, video: video, configuration: configuration, request: request)
      guard let id = reference.sourceTensorId, let item = create.history.item(tensorId: id) else {
        throw ToolError("A reference_video's step is no longer in the project.")
      }
      return (reference, item)
    }
  }

  /// The run's H3 Ref2VA references in request order and their labels, each with where it came
  /// from, refused as the Create screen refuses them (`Ref2VAReferences.problem`).
  private func ref2vaOrder(
    request: GenerationEngine.Request, clips: [(reference: ReferenceVideo, item: HistoryItem)],
    audioFiles: [(url: URL, seconds: Double)], video: VideoModel, configuration: PipelineConfiguration
  ) throws -> (order: Ref2VAReferences.Order, labels: [[String: Any]]) {
    var sources: [(source: Ref2VAReferences.Source, from: [String: Any])] = []
    func clip(_ item: HistoryItem, _ index: Int) -> (Ref2VAReferences.Source, [String: Any])? {
      CreateModel.ref2vaClipSource(item, rate: video.framesPerSecond).map {
        ($0, ["reference_video": index, "history_step": item.id.logicalTime, "step_id": item.tensorId])
      }
    }
    if let first = clips.first, let canvas = clip(first.item, 0) {
      sources.append(canvas)
    } else if request.canvas != nil {
      sources.append((.picture, ["input_image": true]))
    }
    for (index, entry) in clips.enumerated().dropFirst() {
      if let board = clip(entry.item, index) { sources.append(board) }
    }
    sources += request.moodboard.indices.map { (.picture, ["reference_images": $0]) }
    sources += audioFiles.enumerated().map { (.audio(seconds: $1.seconds), ["audio": $0]) }
    let order = Ref2VAReferences.order(
      canvas: nil, moodboard: sources.map(\.source), audioBox: nil, useClipSound: configuration.useClipSound,
      numFrames: configuration.numFrames)
    if let problem = Ref2VAReferences.problem(order: order, numFrames: configuration.numFrames, strength: configuration.strength),
       order.entries.contains(where: { $0.source != .picture })
    {
      throw ToolError(problem)
    }
    let labels = zip(order.entries, sources).map { entry, source -> [String: Any] in
      ["labels": entry.labels, "source": source.from]
    }
    return (order, labels)
  }

  /// generate's `reference_video` (`{"history_step": N}`): a clip of the current project for H3
  /// Ref2VA, refused with the reason the Create screen gives (`ReferenceVideo.problem`), in the
  /// arguments' own words. Its frames are read when the job starts (`CreateModel.run`).
  private func referenceVideo(
    _ value: Any, label: String, video: VideoModel?, configuration: PipelineConfiguration, request: GenerationEngine.Request
  ) throws -> ReferenceVideo {
    guard let object = value as? [String: Any], try AgentStepName.parse(object, "history_step", label: label) != nil else {
      throw ToolError("`reference_video` is {\"history_step\": N} or {\"history_step_id\": ID}, a video step (see list_history).")
    }
    guard let video, video.takesReferences else {
      throw ToolError("\(request.model) doesn't take a reference video: only MiniMax H3 Ref2VA does. See list_models' video_inputs.")
    }
    if request.canvas != nil {
      throw ToolError("reference_video takes input_image's place: leave out input_image (reference_images are Picture 1 and on).")
    }
    if !(configuration.strength >= 1) {
      throw ToolError("reference_video needs strength 1: the video is made from noise, with the clip as its reference.")
    }
    if configuration.numFrames < ReferenceVideo.minimumFrames {
      throw ToolError("reference_video needs num_frames of \(ReferenceVideo.minimumFrames) or more (this run makes \(configuration.numFrames)).")
    }
    let item = try historyItem(object, label: label, canvas: false)
    guard let clip = item.clip else {
      throw ToolError("History step \(item.id.logicalTime) is an image, not a video. See list_history.")
    }
    // As the Create screen refuses it (`ReferenceVideo.problem`): no shorter than a whole reference.
    if CreateModel.referenceFrames(of: clip, rate: video.framesPerSecond) < ReferenceVideo.minimumFrames {
      throw ToolError("History step \(item.id.logicalTime) is too short to be a reference_video: it needs \(ReferenceVideo.minimumFrames) frames at 24 fps, about a second.")
    }
    let size = CreateModel.clipSize(of: item)
    if !ReferenceVideo.isTakenShape(width: size.width, height: size.height) {
      throw ToolError("History step \(item.id.logicalTime) is \(size.width)×\(size.height), outside the 1:4 to 4:1 MiniMax H3 takes, so it can't be a reference_video.")
    }
    return ReferenceVideo(sourceTensorId: item.tensorId, project: create.history.project.name)
  }

  /// The settings a run starts from, layered as Create layers them: the model's recommended
  /// settings and default preset (or with use_app_settings the inspector's values), then `preset`,
  /// then `settings`, then the explicit fields, with a video model's length snapped to the counts
  /// it takes. `sizeGiven` says the caller named the output size; `notes` what was ignored.
  /// `generate` and `edit_image` both start here, so the same arguments mean the same settings.
  func configuration(
    _ arguments: [String: Any], model: String
  ) async throws -> (configuration: PipelineConfiguration, sizeGiven: Bool, notes: [String]) {
    var notes: [String] = []
    var configuration: PipelineConfiguration
    if arguments["use_app_settings"] as? Bool == true {
      guard model == create.selectedModel, let settings = create.settings else {
        throw ToolError("use_app_settings needs `model` to be the app's selected model (\(create.selectedModel ?? "none")).")
      }
      configuration = settings
    } else {
      configuration = try await defaults(for: model)
    }
    if let name = arguments["preset"] as? String {
      try apply(presetNamed: name, model: model, to: &configuration)
    }
    var sizeGiven = false
    if let settings = arguments["settings"] as? [String: Any], !settings.isEmpty {
      let (dump, ignored, lone) = try Self.settingsArgument(settings, seeAlso: "get_settings")
      SettingsRegistry.apply(dump: dump, to: &configuration)
      sizeGiven = dump["width"] != nil || dump["height"] != nil
      if !ignored.isEmpty { notes.append("Ignored unknown settings: \(ignored.joined(separator: ", ")).") }
      if let lone { notes.append(Self.loneDimensionNote(lone)) }
    }
    let width = Self.int(arguments["width"])
    let height = Self.int(arguments["height"])
    if width != nil || height != nil {
      configuration.width = Self.roundTo64(width ?? configuration.width)
      configuration.height = Self.roundTo64(height ?? configuration.height)
      sizeGiven = true
    }
    if let steps = Self.int(arguments["steps"]) { configuration.steps = max(steps, 1) }
    if let guidance = Self.double(arguments["guidance_scale"]) { configuration.guidanceScale = Float(guidance) }
    if let strength = Self.double(arguments["strength"]) { configuration.strength = Float(min(max(strength, 0), 1)) }
    if let sound = arguments["use_clip_sound"] {
      guard Self.isBoolean(sound), let sound = sound as? Bool else { throw ToolError("`use_clip_sound` is true or false.") }
      configuration.useClipSound = sound
    }
    if let video = VideoModel(model: model, loras: configuration.loras.compactMap(\.file)) {
      if let frames = Self.int(arguments["num_frames"]) {
        configuration.numFrames = video.snapped(frames)
      } else if let seconds = Self.double(arguments["seconds"]) {
        configuration.numFrames = video.snapped(Int((seconds * video.framesPerSecond).rounded()) + 1)
      } else {
        configuration.numFrames = video.snapped(configuration.numFrames)
      }
    }
    // Where `CreateModel.generate(forAgent:)` will run it.
    try await checkVAE(
      configuration, model: model, target: create.models.contains { $0.file == model } ? .local : create.runTarget)
    return (configuration, sizeGiven, notes)
  }

  /// Refuses a `settings` `autoencoder` that can't name a VAE file (a path, an empty name), which
  /// the setting would otherwise read as Model Default.
  /// An agent's `settings` argument as a settings dump, the keys in it that aren't settings
  /// (`model` and `seed` are read as arguments of their own, and `Snapback.anyModelKey`, which
  /// copied settings carry, is accepted without a note), and a `width` or `height` left out because
  /// `settings` changes the size only with both, as Paste Settings does
  /// (`DrawThingsJSON.withoutLoneDimension`). The values are taken as the agent gives them, for
  /// whatever model it names.
  static func settingsArgument(_ settings: [String: Any], seeAlso tool: String) throws -> (
    dump: [String: JSONValue], ignored: [String], loneDimension: String?
  ) {
    try checkVAEArgument(settings)
    let loneDimension = ["width", "height"].filter { settings[$0] != nil }
    let lone = loneDimension.count == 1 ? loneDimension[0] : nil
    let data = try JSONSerialization.data(withJSONObject: settings)
    guard let pasted = DrawThingsJSON.decode(data) else {
      if let lone, settings.keys.allSatisfy({ $0 == lone || $0 == "model" || $0 == "seed" || $0 == Snapback.anyModelKey }) {
        throw ToolError(Self.loneDimensionNote(lone))
      }
      throw ToolError("None of the keys in `settings` are settings Atelier knows. See \(tool).")
    }
    let ignored = settings.keys.filter {
      pasted.dump[$0] == nil && $0 != lone && $0 != "model" && $0 != "seed" && $0 != Snapback.anyModelKey
    }
    return (pasted.dump, ignored.sorted(), lone)
  }

  static func loneDimensionNote(_ dimension: String) -> String {
    "Ignored `\(dimension)` in `settings`, which changes the size only with both `width` and `height`; the `\(dimension)` argument sets one side."
  }

  private static func checkVAEArgument(_ settings: [String: Any]) throws {
    guard let value = settings["autoencoder"], !(value is NSNull) else { return }
    guard let file = value as? String, VAEChoices.validFile(file) != nil else {
      throw ToolError("`autoencoder` is a VAE file name from list_models' vaes, or null for the model's own.")
    }
  }

  /// Refuses a VAE (`autoencoder`) a run of `model` on `target` couldn't use, before anything is
  /// queued or changed: the run itself would refuse it (`VAEChoices.override`, or
  /// `RemoteBackend.submit` and the server's own check) only once its turn came.
  private func checkVAE(_ configuration: PipelineConfiguration, model: String, target: JobTarget) async throws {
    guard let file = configuration.autoencoder else { return }
    guard target != .local else {
      do {
        _ = try await VAEChoices.checked(
          model: model, file: file, loras: configuration.loras.compactMap(\.file), families: VAEFamilies.current())
      } catch {
        throw ToolError(error.localizedDescription + " See list_models' vaes.")
      }
      return
    }
    guard let catalog = create.serverCatalog else { return }
    let server = create.runTargetServerName ?? "The server"
    let offer = VAEChoices.offer(for: model, serverOffers: catalog.vaes, serverName: server)
    guard file != offer.modelDefault else { return }
    if let reason = offer.unavailableReason { throw ToolError(reason) }
    if !offer.options.contains(where: { $0.file == file }) {
      throw ToolError("\(server) has no VAE \(VAEChoices.name(of: file)) that fits \(model). Pick another, or null for Model Default.")
    }
  }

  /// Queues `request` as an agent's run and waits for the step it saves, showing what it's doing
  /// in the Agents settings tab and reporting its progress. `target`, `detached` and `project`
  /// are `CreateModel.generate(forAgent:)`'s, and so is the project returned with the step: the
  /// one it was saved into, which a rename while it waited reopened under another name.
  func run(
    _ request: GenerationEngine.Request, target: JobTarget? = nil, detached: Bool = false, project: String? = nil,
    summary: String, progress: @escaping (Progress) -> Void
  ) async throws -> (item: HistoryItem, project: Project) {
    var request = request
    request.agentJobID = ToolContext.current.jobID
    activity = "Waiting: “\(summary)”"
    progress(Progress(step: 0, total: nil, message: "Waiting for the current run to finish", isQueued: true))
    defer { activity = nil }
    return try await create.generate(forAgent: request, target: target, detached: detached, project: project) { [weak self] update in
      guard case .state(let state) = update else { return }
      let message = Self.describe(state)
      var step = 0
      var total: Int?
      if case .generating(let current, let all) = state {
        step = current
        total = all
      }
      self?.activity = "\(message): “\(summary)”"
      progress(Progress(step: step, total: total, message: message))
    }
  }

  /// `project`, or the one now open under its name when it was closed since it was handed back
  /// (a rename between the save and the answer closes it, `HistoryStore.renameCurrent`).
  func reopened(_ project: Project) -> Project {
    project.isOpen ? project : create.history.project(named: project.name) ?? project
  }

  /// What a finished run answers with: the file written, the image inline and the structured
  /// result (plus `extra`). `saved` is the project the step is in when that may not be the open
  /// one (a detached job's, `JobQueue.Job.project`).
  func result(
    of item: HistoryItem, in saved: Project? = nil, model: String, configuration: PipelineConfiguration, seed: UInt32,
    summary: String, notes: [String], arguments: [String: Any], extra: [String: Any] = [:]
  ) async throws -> [String: Any] {
    let saved = reopened(saved ?? create.history.project)
    let png = try await create.history.pngData(item, in: saved)
    // A client on another device can't open a file here: it gets the image inline only.
    var url: URL?
    if !ToolContext.current.isRemote {
      let file = try Self.outputURL(
        arguments["save_to"] as? String, name: "\(saved.name) \(item.id.logicalTime)-\(item.sidecar.seed)",
        extension: item.isVideo ? item.videoExtension : "png")
      if item.isVideo {
        try await create.history.exportVideo(item, to: file)
      } else {
        try png.write(to: file)
      }
      url = file
    }

    let project = saved.name
    let seconds = item.sidecar.durationSeconds
    lastResult = "“\(summary)” saved to \(project) in \(GenerationTime.text(seconds))"
    var text =
      "Saved to Atelier project “\(project)” (step \(item.id.logicalTime), step_id \(item.tensorId))\(url.map { " and \($0.path)" } ?? "").\n"
      + "Model \(model), \(configuration.width)×\(configuration.height), \(configuration.steps) steps, "
      + "guidance \(configuration.guidanceScale), seed \(seed), \(GenerationTime.text(seconds))."
    if let clip = item.clip {
      text += "\nVideo: " + ClipBadge.length(clip) + ". The image below is its first frame."
    }
    if let timings = item.sidecar.timings { text += "\nTimings: " + timings.lines.joined(separator: "; ") + "." }
    if !notes.isEmpty { text += "\n" + notes.joined(separator: "\n") }
    var content: [[String: Any]] = [["type": "text", "text": text]]
    if arguments["include_image"] as? Bool != false, let image = ImageLoader.image(from: png, maxSide: 1024),
      let preview = Self.jpeg(image)
    {
      content.append(["type": "image", "data": preview.base64EncodedString(), "mimeType": "image/jpeg"])
    }
    var structured: [String: Any] = [
      "project": project, "history_step": item.id.logicalTime, "step_id": item.tensorId, "model": model,
      "seed": Int(seed), "width": configuration.width, "height": configuration.height,
      "steps": configuration.steps, "duration_seconds": seconds,
    ]
    if let url { structured["path"] = url.path }
    if let timings = item.sidecar.timings { structured["timings"] = timings.json }
    if let clip = item.clip {
      structured["frames"] = clip.frameCount
      structured["frames_per_second"] = clip.framesPerSecond
      structured["has_audio"] = clip.audioId != nil
    }
    structured.merge(extra) { _, new in new }
    return ["content": content, "structuredContent": structured]
  }

  /// `generate` with use_canvas: the request the Generate button would queue (`screenRequest`),
  /// run where Generate would run it, so the canvas region, mask and Merge into Image behave as
  /// they do for the user, merge and layered storage included (`CreateModel.run`).
  private func generateFromCanvas(
    _ arguments: [String: Any], progress: @escaping (Progress) -> Void
  ) async throws -> [String: Any] {
    guard arguments["use_app_settings"] as? Bool == true else {
      throw ToolError("use_canvas runs the Create screen as Generate would, so it needs use_app_settings: true too.")
    }
    if arguments["input_image"] != nil {
      throw ToolError("use_canvas takes the canvas as the input, so leave out input_image; put an image there with set_canvas_image.")
    }
    // Only what Generate would send goes: anything else is changed on the screen first, where the
    // user sees it.
    let screenFields = [
      "prompt", "negative_prompt", "model", "preset", "settings", "width", "height", "steps", "guidance_scale",
      "strength", "reference_images", "num_frames", "seconds", "audio", "reference_video", "use_clip_sound",
    ]
    let extra = screenFields.filter { arguments[$0] != nil }
    if !extra.isEmpty {
      throw ToolError(
        "With use_canvas, generate runs the Create screen as it is, so it doesn't take \(extra.joined(separator: ", ")). Change them with set_create_screen first.")
    }
    if create.models.isEmpty { await create.refreshModelList() }
    await create.modelLoaded()
    // As Generate does: a result still being saved is the input once it has its step.
    if create.inputIsUnsaved {
      let saved = await create.inputSaved()
      try Task.checkCancellation()
      guard saved else { throw ToolError(CreateModel.inputNotSavedNote) }
    }
    // As Generate does: a selection made with the Select tool and not yet in the mask goes in
    // first (one “Add Selection” step), waiting for it if it's still being worked out.
    var selectionNote: String?
    var selectionAdded = false
    var selectionStep: String?
    // As Generate does: a clip's moodboard and audio still coming back are part of the screen.
    func waitForInputs() async throws {
      let landed = await create.inputsBroughtBack()
      try Task.checkCancellation()
      guard landed else { throw ToolError(CreateModel.inputsLostNote) }
    }
    try await waitForInputs()
    // A Generate press already waiting on it, or on that save, goes first.
    while create.waitsForSelection || create.waitsForSave {
      try Task.checkCancellation()
      try await Task.sleep(for: .milliseconds(20))
    }
    if create.hasPendingSelection {
      let settled = await create.settlePendingSelection()
      // A call given up on adds nothing to the user's mask.
      try Task.checkCancellation()
      if settled {
        await Self.settleUndo()
        try Task.checkCancellation()
        let before = create.canvasMask
        selectionNote = Self.asOneUndoStep { create.addPendingSelection(undoManager: $0) }
        selectionAdded = create.canvasMask != before
        // The step's name as it is: a user's change still open joins its own step.
        if selectionAdded { selectionStep = Self.mainWindowUndoManager?.undoActionName }
      } else {
        selectionNote = CreateModel.selectionTimedOutNote
      }
    }
    if let problem = create.runTargetProblem {
      throw ToolError(problem + (create.runTargetMaskProblem != nil ? " (set_canvas_mask with clear: true clears it)" : ""))
    }
    // As Generate is disabled for it: a reference video the settings can't take.
    if let problem = create.referenceVideoProblem { throw ToolError(problem + " Change it with set_create_screen.") }
    if let problem = create.ideogram46Problem { throw ToolError(problem + " Change it with set_create_screen.") }
    // The screen's VAE, as the run would refuse it once its turn came, before anything is written.
    if let settings = create.settings, let model = create.selectedModel {
      try await checkVAE(settings, model: model, target: create.runTarget)
    }
    // What History doesn't have yet goes in first, as Generate does, so the run follows it, with
    // any clip's settings loaded during the waits above or this one, and its model's defaults.
    // (With no model selected, a load given up on stays marked as loading.)
    repeat {
      try await waitForInputs()
      await create.modelLoaded()
      await create.recordEntriesBeforeRun()
    } while create.inputsComing != nil || (create.isLoadingModel && create.selectedModel != nil)
    guard var request = create.screenRequest(), let model = create.selectedModel else {
      throw ToolError(create.errorMessage ?? "The Create screen has no model or settings loaded yet.")
    }
    // As Generate does: the canvas image remembers the mask it's queued with.
    create.rememberCanvasMask()
    // The request's own canvas, not what the canvas shows: while a run's preview covers it, Generate
    // still takes the image beneath.
    guard request.canvas != nil || request.referenceVideo != nil else {
      if !create.canvasShowsImage { try canvasImage() }
      throw ToolError(
        create.canvasMode == .generate
          ? "The canvas is in Generate mode, so a run wouldn't take it. Call set_create_screen with canvas_mode \"edit\"."
          : "Edit means nothing to this model at Strength 100% with no mask: paint a mask (set_canvas_mask) or lower `strength` (set_create_screen).")
    }
    let seed: UInt32
    if let value = Self.int(arguments["seed"]) {
      guard value >= 0, value <= Int(UInt32.max) else { throw ToolError("`seed` must be 0–4294967295.") }
      seed = UInt32(value)
    } else {
      seed = create.seedLocked ? create.seed : UInt32.random(in: 0...UInt32.max)
    }
    request.seed = seed
    // The moodboard's audio files (H3 Ref2VA) get copies of their own, as Generate's jobs do.
    guard create.snapshotBoardAudio(&request) else { throw ToolError("Couldn't copy an audio file on the moodboard for the job.") }
    if create.videoModel?.takesAudio == true, create.audio.url != nil { request.audio = create.audio.snapshot() }
    let region = request.merge?.placement.cropRect ?? create.canvasPlacement?.cropRect
    let merged = request.merge != nil

    let skippedNote = Self.skippedLoRANote(
      loras: request.configuration.loras.compactMap(\.file), model: model, refiner: request.configuration.refinerModel,
      catalog: loraCatalog, ran: true)

    let summary = String(request.prompt.prefix(60))
    let (item, returned) = try await run(request, target: create.runTarget, summary: summary, progress: progress)
    let savedIn = reopened(returned)
    // The step it followed is the saved-into project's, which may not be the open one now.
    let parent: HistoryItem?
    if savedIn === create.history.project {
      parent = item.inputTensorId.flatMap { create.history.item(tensorId: $0) }
    } else if let input = item.inputTensorId {
      parent = await savedIn.read { project in
        let tree = project.tree()
        return tree.step(tensorId: input).flatMap { tree.items[$0] }
      }
    } else {
      parent = nil
    }
    // The saved image's own size: a merged one is the whole (maybe grown) image, not the frame.
    let saved = await savedIn.read { $0.image(for: item) }
    let size = saved.map { ["width": $0.width, "height": $0.height] } ?? ["width": item.sidecar.width, "height": item.sidecar.height]
    var notes: [String] = []
    if selectionAdded {
      notes.append("The Select tool's selection was added to the mask first\(selectionStep.map { " (⌘Z step “\($0)”)" } ?? "").")
    }
    if let selectionNote { notes.append(selectionNote) }
    if merged { notes.append("Merged into the whole image (\(size["width"]!)×\(size["height"]!)).") }
    if let parent { notes.append("It follows history step \(parent.id.logicalTime).") }
    var structured: [String: Any] = [
      "parent_history_step": parent?.id.logicalTime ?? NSNull(), "parent_step_id": parent?.tensorId ?? NSNull(), "merged": merged,
      "selection_added": selectionAdded, "selection_undo_step": selectionStep ?? NSNull(),
      "canvas_size": size,
      "region": region.map(Self.json) ?? NSNull(),
    ]
    if let skippedNote {
      notes.append(skippedNote)
      structured["note"] = skippedNote
    }
    return try await result(
      of: item, in: savedIn, model: model, configuration: request.configuration, seed: seed, summary: summary, notes: notes,
      arguments: arguments, extra: structured)
  }

  // MARK: - Jobs

  /// Runs generate as a job. In the background it answers with the job id once the arguments
  /// check out; otherwise it waits for the result, streaming progress. Nothing that happens to
  /// the call stops the run; cancel_job and the Queue do.
  private func startGenerate(
    _ arguments: [String: Any], progress: @escaping (Progress) -> Void
  ) async throws -> [String: Any] {
    try await startJob(
      tool: "generate", label: (arguments["prompt"] as? String) ?? create.prompt,
      background: arguments["background"] as? Bool == true, progress: progress
    ) { [weak self] update in
      guard let self else { throw CancellationError() }
      return try await self.generate(arguments, progress: update)
    }
  }

  /// Runs `work` as a job (see `startGenerate`): `work` reports progress, and its first report
  /// means its arguments checked out.
  func startJob(
    tool: String, label: String, colorMatch: ColorMatch.Job? = nil, edit: Edit.Job? = nil, depthMap: DepthMap.Job? = nil,
    snapback: Snapback.Job? = nil, background: Bool,
    progress: @escaping (Progress) -> Void,
    work: @escaping (@escaping (Progress) -> Void) async throws -> [String: Any]
  ) async throws -> [String: Any] {
    pruneJobs()
    let job = Job(id: AgentTasks.newJobID(), tool: tool, label: label, colorMatch: colorMatch, edit: edit, depthMap: depthMap, snapback: snapback)
    jobs[job.id] = job
    if !background, !ToolContext.current.createsTasks { job.onProgress = progress }
    var context = ToolContext.current
    context.jobID = job.id
    job.task = Task {
      do {
        let result = try await ToolContext.$current.withValue(context) {
          try await work { update in
            job.accepted = true
            job.progress = update
            job.updatedAt = Date()
            job.onProgress?(update)
          }
        }
        job.result = result
      } catch is CancellationError {
        job.wasCancelled = true
      } catch {
        job.error = error.localizedDescription
      }
      job.accepted = true
      job.finishedAt = Date()
      job.updatedAt = job.finishedAt ?? Date()
      job.onProgress = nil
    }

    return try await answer(job, background: background, progress: progress)
  }

  /// A job call's answer: for a call that declared the Tasks extension, a task once its arguments
  /// check out (the outcome itself if it's already over); in the background its summary then;
  /// else its outcome once it ends.
  private func answer(_ job: Job, background: Bool, progress: @escaping (Progress) -> Void) async throws -> [String: Any] {
    if ToolContext.current.createsTasks {
      // Bad arguments are the call's own error, not a task (no task is made for them), and the
      // task is only returned once tasks/get can read it (Tasks: Task Creation): it's in `jobs`.
      await waitUntil { job.accepted }
      // The call itself was cancelled (its stream closed) before the job checked its arguments.
      guard job.accepted else { throw CancellationError() }
      if job.finishedAt != nil { return try Self.outcome(of: job) }
      return AgentTasks.createResult(Self.snapshot(job), isRemote: ToolContext.current.isRemote)
    }
    if background {
      // Bad arguments fail here rather than in the first get_job.
      await waitUntil { job.accepted }
      if let error = job.error { throw ToolError(error) }
      var summary = Self.summary(job)
      summary["note"] = "Running in the background. Call get_job with this job_id to wait for it."
      return try Self.textResult(json: summary)
    }
    if job.onProgress == nil { job.onProgress = progress }
    // A cancelled call only stops waiting: clients cancel calls they give up on (Claude's
    // bridge does at three minutes), so only cancel_job and the Queue stop the run itself.
    await waitUntil { job.finishedAt != nil }
    job.onProgress = nil
    guard job.finishedAt != nil else {
      throw ToolError("Stopped waiting; \(job.id) is still running. Call get_job to collect it.")
    }
    return try Self.outcome(of: job)
  }

  private func getJob(_ arguments: [String: Any], progress: @escaping (Progress) -> Void) async throws -> [String: Any] {
    pruneJobs()
    let job = try job(arguments)
    let wait = Double(min(max(Self.int(arguments["wait_seconds"]) ?? 30, 0), 60))
    if wait > 0 {
      let deadline = Deadline()
      let timer = Task {
        try? await Task.sleep(for: .seconds(wait))
        deadline.hasPassed = true
      }
      defer { timer.cancel() }
      var reported = -1
      for await (step, isOver) in Observations({ @MainActor in
        (job.progress.step, job.finishedAt != nil || deadline.hasPassed)
      }) {
        if isOver { break }
        if step != reported {
          reported = step
          progress(job.progress)
        }
      }
    }
    guard job.finishedAt != nil else { return try Self.textResult(json: Self.summary(job)) }
    return try Self.outcome(of: job)
  }

  private func cancelJob(_ arguments: [String: Any]) throws -> [String: Any] {
    pruneJobs()
    let job = try job(arguments)
    if job.finishedAt == nil { job.task?.cancel() }
    return try Self.textResult(json: Self.summary(job))
  }

  private func job(_ arguments: [String: Any]) throws -> Job {
    let id = arguments["job_id"] as? String ?? ""
    guard let job = jobs[id] else { throw ToolError("No job “\(id)”. Jobs last an hour and end when Atelier quits; see list_jobs.") }
    return job
  }

  /// Drops finished jobs an hour after they ended (a task's `ttlMs`), and the oldest past
  /// `AgentTasks.finishedLimit`. Runs whenever jobs are started or read, so an expired one is
  /// never answered.
  private func pruneJobs() {
    let finished = jobs.values.compactMap { job in job.finishedAt.map { (id: job.id, finishedAt: $0) } }
    for id in AgentTasks.expired(finished: finished) {
      jobs[id] = nil
    }
  }

  // MARK: - Tasks

  /// tasks/get's DetailedTask for a job, shaped for `context` (the reader's: a reader on another
  /// device gets no paths, whoever started it), or nil when there's no such job (never was, or
  /// expired, or Atelier quit since).
  func task(_ id: String, context: ToolContext) -> [String: Any]? {
    pruneJobs()
    guard let job = jobs[id] else { return nil }
    return ToolContext.$current.withValue(context) {
      AgentTasks.taskJSON(Self.snapshot(job), detailed: true, isRemote: context.isRemote)
    }
  }

  func hasTask(_ id: String) -> Bool {
    pruneJobs()
    return jobs[id] != nil
  }

  /// tasks/cancel: as cancel_job. False when there's no such job; a finished one is left as it
  /// ended (cancelling is a request, and the ack doesn't promise `cancelled`).
  func cancelTask(_ id: String) -> Bool {
    pruneJobs()
    guard let job = jobs[id] else { return false }
    if job.finishedAt == nil { job.task?.cancel() }
    return true
  }

  /// A job as its task: a finished one's state is what the call would have answered, read
  /// under the current `ToolContext`.
  private static func snapshot(_ job: Job) -> AgentTasks.Snapshot {
    let state: AgentTasks.State
    if job.finishedAt == nil {
      state =
        job.progress.isQueued
        ? .waiting(message: job.progress.message)
        : .running(message: job.progress.message, step: job.progress.step, total: job.progress.total)
    } else {
      do {
        state = .done(result: try outcome(of: job))
      } catch is CancellationError {
        state = .cancelled
      } catch {
        state = .toolError(error.localizedDescription)
      }
    }
    return AgentTasks.Snapshot(id: job.id, state: state, createdAt: job.startedAt, updatedAt: job.updatedAt, finishedAt: job.finishedAt)
  }

  /// A finished job's answer: what generate returns, or its error.
  private static func outcome(of job: Job) throws -> [String: Any] {
    if job.wasCancelled { throw CancellationError() }
    if let error = job.error { throw ToolError(error) }
    guard var result = job.result else { throw ToolError("\(job.id) hasn't finished.") }
    if var structured = result["structuredContent"] as? [String: Any] {
      structured["job_id"] = job.id
      // match_colors and edit_image_look answer in JSON, which says it too.
      if job.isLabelled { result = try textResult(json: structured) }
      result["structuredContent"] = structured
    }
    // A job a client on this Mac started names its files; another device can't open them.
    return ToolContext.current.isRemote ? AgentPathGuard.strippingPaths(result) : result
  }

  private static func summary(_ job: Job) -> [String: Any] {
    var summary: [String: Any] = [
      "job_id": job.id, "tool": job.tool, "status": job.status, job.isLabelled ? "label" : "prompt": shortened(job.label),
      "elapsed_seconds": Int((job.finishedAt ?? Date()).timeIntervalSince(job.startedAt)),
    ]
    if job.finishedAt == nil {
      summary["message"] = job.progress.message
      if job.progress.step > 0 { summary["step"] = job.progress.step }
      if let total = job.progress.total { summary["total_steps"] = total }
    }
    if let error = job.error { summary["error"] = ToolContext.current.isRemote ? AgentPathGuard.redactingPaths(error) : error }
    if let structured = job.result?["structuredContent"] as? [String: Any] {
      summary["history_step"] = structured["history_step"]
      summary["step_id"] = structured["step_id"]
      summary["project"] = structured["project"]
      if !ToolContext.current.isRemote { summary["path"] = structured["path"] }
      summary["timings"] = structured["timings"]
    }
    return summary
  }

  // MARK: - Create screen

  func createScreen() -> [String: Any] {
    let all = create.values(for: SettingsRegistry.all.map(\.id))
    let changed = create.values(for: create.changedSettings.map(\.id))
    return [
      "model": create.selectedModel ?? NSNull(),
      "model_name": create.selectedModelInfo?.name ?? NSNull(),
      "loading_model": create.isLoadingModel,
      "prompt": create.prompt,
      "negative_prompt": create.negativePrompt,
      "style": create.style?.name ?? NSNull(),
      "styled_prompt": create.style == nil ? NSNull() : create.styledPrompts.prompt,
      "trigger_words": triggerWordsState(),
      "style_tags": create.style.map { style in
        Dictionary(uniqueKeysWithValues: style.tags.map { ($0, $0 == Style.subject ? create.prompt : create.styleValues[$0] ?? "") })
      } ?? NSNull(),
      "seed": Int(create.seed),
      "random_seed": !create.seedLocked,
      "count": create.count,
      "settings": create.settings == nil ? NSNull() : Self.jsonObject(DrawThingsJSON.encode(all, model: nil, seed: nil)),
      "changed_from_defaults": Self.jsonObject(DrawThingsJSON.encode(changed, model: nil, seed: nil)),
      // Images only: a video's or audio file's entry (H3 Ref2VA's) is no reference image.
      "reference_images": create.moodboard.items.filter(\.isImage).count,
      "moodboard": moodboardState(),
      "layout_editor": create.layout != nil ? "open" : create.layoutFormat == nil ? "not available for this model" : "closed",
      "canvas_has_image": create.image != nil,
      "canvas": canvasState(),
      "busy": create.workUnderway ?? NSNull(),
      // The clip on the canvas Generate sends as H3 Ref2VA's reference video.
      "reference_video": create.referenceClip.map {
        ["history_step": $0.id.logicalTime, "step_id": $0.tensorId, "frames": $0.clip?.frameCount ?? 0] as [String: Any]
      } ?? NSNull(),
      "labels": screenLabels() ?? NSNull(),
    ]
  }

  /// H3 Ref2VA's references on the Create screen in request order, each with its labels as the
  /// screen badges them (`CreateModel.ref2vaRoles`) and where it is: the canvas, a moodboard
  /// position (1-based, as get_moodboard counts), the Audio box. Nil for other models.
  private func screenLabels() -> [[String: Any]]? {
    guard let roles = create.ref2vaRoles else { return nil }
    var labels: [[String: Any]] = []
    func split(_ role: String) -> [String] { role.components(separatedBy: " · ") }
    if let canvas = roles.canvas { labels.append(["labels": split(canvas), "source": "canvas"]) }
    for (index, slot) in create.ref2vaBoardSlots.enumerated() {
      guard case .sent = slot, roles.board.indices.contains(index), let role = roles.board[index] else { continue }
      labels.append(["labels": split(role), "source": "moodboard", "position": index + 1])
    }
    if let box = roles.audioBox { labels.append(["labels": split(box), "source": "audio_box"]) }
    return labels
  }

  /// The selected LoRAs' trigger words and whether each is on: what Generate puts in front of the
  /// prompt (unless the prompt has the word already, it's a JSON prompt, or the LoRA is for another
  /// model family).
  private func triggerWordsState() -> [[String: Any]] {
    create.screenTriggerWordSources.flatMap { source in
      source.words.map { word -> [String: Any] in
        ["lora": source.file, "word": word, "on": create.isTriggerWordOn(word, of: source)]
      }
    }
  }

  /// set_create_screen's `trigger_words`: each `{lora, word, on}` turns a selected LoRA's word on
  /// or off. `lora` is the file or the name; a word the LoRA doesn't have is left out with a note.
  private func setTriggerWords(_ entries: [Any], notes: inout [String]) throws {
    let sources = create.screenTriggerWordSources
    let names = Dictionary(
      (create.library.map(create.availableLoRAs(in:)) ?? []).map { ($0.file, $0.name) }, uniquingKeysWith: { first, _ in first })
    var changes: [(source: TriggerWords.Source, word: String, on: Bool)] = []
    for entry in entries {
      guard let entry = entry as? [String: Any], let lora = entry["lora"] as? String, let word = entry["word"] as? String,
            let on = entry["on"] as? Bool
      else { throw ToolError("Each `trigger_words` entry is {\"lora\": file or name, \"word\": text, \"on\": true or false}.") }
      guard
        let source = sources.first(where: { $0.file == lora })
          ?? sources.first(where: { names[$0.file]?.caseInsensitiveCompare(lora) == .orderedSame })
      else {
        notes.append("\(lora) isn't a selected LoRA with trigger words, so its “\(word)” was ignored.")
        continue
      }
      guard let match = source.words.first(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) else {
        notes.append("\(source.file) has no trigger word “\(word)” (it has \(source.words.joined(separator: ", "))).")
        continue
      }
      changes.append((source, match, on))
    }
    Self.asOneUndoStep { create.setTriggerWords(changes, undoManager: $0, actionName: "Agent Trigger Words") }
  }

  private func setCreateScreen(_ arguments: [String: Any]) async throws -> [String: Any] {
    if create.models.isEmpty { await create.refreshModelList() }
    var notes: [String] = []

    if let name = arguments["model"] as? String {
      let model = try resolveModel(name)
      if model != create.selectedModel { create.selectedModel = model }
    }
    await create.modelLoaded()
    guard var model = create.selectedModel else { throw ToolError("No model is downloaded.") }

    var preset: Preset?
    if let name = arguments["preset"] as? String {
      // This model's or a shared preset first, else one for another downloaded model.
      let named = presets.presets.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
      guard
        let found = named.first(where: { $0.model == nil || $0.model == model })
          ?? named.first(where: { preset in create.models.contains { $0.file == preset.model } })
      else { throw ToolError("No preset “\(name)” for a downloaded model. See list_presets.") }
      preset = found
      if let other = found.model, other != model {
        // Switches models, applying the preset once the new model's defaults load. Undo can't
        // go back across a model switch, so the step starts from what that gives.
        create.apply(found, undoManager: nil)
        await create.modelLoaded()
        preset = nil
        model = create.selectedModel ?? model
      }
    }
    // The preset or reset and the edits after it are one ⌘Z step, registered once at the end,
    // and only when something changed. What it undoes back to is read after the last wait, so
    // an edit the user made meanwhile stays out of it.
    await Self.settleUndo()
    let before = create.settings
    if let preset {
      create.apply(preset, undoManager: nil)
    } else if arguments["preset"] == nil, arguments["reset_settings"] as? Bool == true {
      create.resetToModelDefaults(undoManager: nil)
    }

    guard var configuration = create.settings else {
      throw ToolError(create.errorMessage ?? "\(model)'s settings didn't load.")
    }
    if let settings = arguments["settings"] as? [String: Any], !settings.isEmpty {
      let (dump, ignored, lone) = try Self.settingsArgument(settings, seeAlso: "get_create_screen")
      SettingsRegistry.apply(dump: dump, to: &configuration)
      if !ignored.isEmpty { notes.append("Ignored unknown settings: \(ignored.joined(separator: ", ")).") }
      if let lone { notes.append(Self.loneDimensionNote(lone)) }
    }
    let width = Self.int(arguments["width"])
    let height = Self.int(arguments["height"])
    if width != nil || height != nil {
      configuration.width = Self.roundTo64(width ?? configuration.width)
      configuration.height = Self.roundTo64(height ?? configuration.height)
    }
    if let steps = Self.int(arguments["steps"]) {
      configuration.steps = max(steps, 1)
    }
    if let guidance = Self.double(arguments["guidance_scale"]) {
      configuration.guidanceScale = Float(guidance)
    }
    if let strength = Self.double(arguments["strength"]) {
      configuration.strength = Float(min(max(strength, 0), 1))
    }
    let frames = Self.int(arguments["num_frames"])
    let seconds = Self.double(arguments["seconds"])
    if frames != nil || seconds != nil {
      if let video = VideoModel(model: model, loras: configuration.loras.compactMap(\.file)) {
        configuration.numFrames = video.snapped(frames ?? Int((seconds! * video.framesPerSecond).rounded()) + 1)
      } else {
        notes.append("\(model) isn't a video model, so num_frames and seconds were ignored.")
      }
    }
    // Should the model have changed under it anyway, undo can't go back across that: the step
    // starts from the new model's values, as the inspector's own undo does.
    if let settings = arguments["settings"] as? [String: Any], settings["autoencoder"] is String {
      try await checkVAE(configuration, model: model, target: create.runTarget)
    }
    let restoring = before?.model == configuration.model ? before : create.settings
    if let restoring, !Self.sameSettings(restoring, configuration) {
      Self.asOneUndoStep {
        create.replaceSettings(with: configuration, restoring: restoring, actionName: "Agent Settings", undoManager: $0)
      }
    }

    if let entries = arguments["trigger_words"] {
      guard let entries = entries as? [Any] else { throw ToolError("`trigger_words` is an array of {lora, word, on}.") }
      try setTriggerWords(entries, notes: &notes)
    }
    if let prompt = arguments["prompt"] as? String {
      // With the Layout editor open, the boxes glide to the new layout instead of jumping.
      withAnimation(create.layout == nil ? nil : .smooth(duration: 0.8)) { create.prompt = prompt }
    }
    if let open = arguments["layout_editor"] as? Bool {
      if !open {
        create.closeLayout()
      } else if create.layoutFormat == nil {
        notes.append("\(model) doesn't take layout prompts, so the Layout editor stayed closed.")
      } else if create.layout == nil {
        create.openLayout()
        if create.layout == nil { notes.append("The prompt is an instruction caption, not a layout, so the Layout editor stayed closed.") }
      }
    }
    if let negative = arguments["negative_prompt"] as? String { create.negativePrompt = negative }
    if let value = Self.int(arguments["seed"]) {
      guard value >= 0, value <= Int(UInt32.max) else { throw ToolError("`seed` must be 0–4294967295.") }
      create.seed = UInt32(value)
      create.seedLocked = true
    }
    if let random = arguments["random_seed"] as? Bool { create.seedLocked = !random }
    if let count = Self.int(arguments["count"]) {
      let counts = [1, 2, 3, 4, 6, 8, 12, 16]
      guard counts.contains(count) else { throw ToolError("`count` must be one of 1, 2, 3, 4, 6, 8, 12 or 16.") }
      create.count = count
    }
    if let mode = arguments["canvas_mode"] as? String {
      guard let canvasMode = CreateModel.CanvasMode(rawValue: mode) else {
        throw ToolError("`canvas_mode` is \"generate\" or \"edit\".")
      }
      create.canvasMode = canvasMode
      if canvasMode == .edit, create.effectiveCanvasMode == .generate {
        notes.append("Edit means nothing to \(model) at Strength 100% with no mask, so runs still generate from the prompt alone until you paint a mask (set_canvas_mask) or lower `strength`.")
      }
    }
    if let merge = arguments["merge_into_image"] as? Bool { create.mergeIntoImage = merge }
    if let settings = create.settings, let model = create.selectedModel,
       let note = Self.skippedLoRANote(
         loras: settings.loras.compactMap(\.file), model: model, refiner: settings.refinerModel, catalog: loraCatalog, ran: false)
    {
      notes.append(note)
    }

    var result = createScreen()
    if !notes.isEmpty { result["notes"] = notes }
    return try Self.textResult(json: result)
  }

  // MARK: - Canvas

  /// The canvas as an agent sees it: what's on it, the frame, the region of the image the frame
  /// shows (all in the image's pixels from its top left), the mode and the mask.
  func canvasState() -> [String: Any] {
    let shows =
      create.canvasClip != nil ? "video" : create.canvasShowsImage ? "image" : create.image != nil ? "run preview" : "empty"
    var state: [String: Any] = [
      "has_image": create.canvasShowsImage,
      "shows": shows,
      "canvas_mode": create.canvasMode.rawValue,
      // Edit means nothing at Strength 100% with no mask, so runs fall back to Generate.
      "canvas_mode_in_effect": create.effectiveCanvasMode.rawValue,
      "merge_into_image": create.mergeIntoImage,
      "merge_applies": create.canMergeIntoImage,
      "can_paint_mask": create.canPaintMask,
      // Colours painted on the image (set_canvas_paint), which the next Edit run takes.
      "has_paint": create.canvasShowsImage && create.canvasPaint?.mayHaveColor == true,
      // Show/Hide Mask and Paint: hidden, both are kept but runs go without them (`hidden` on
      // set_canvas_mask and set_canvas_paint).
      "layers_hidden": create.canvasShowsImage && create.canToggleLayers && create.layersHidden,
    ]
    // The Select tool's selection not yet in the mask, which Generate (and use_canvas) adds first.
    let session = create.autoMask
    if create.hasPendingSelection {
      state["pending_selection"] = [
        "points": session.points.count,
        "box": session.box.map(Self.json) ?? NSNull(),
        "subject": session.prompt.subject,
        "shape": session.shape.map { shape -> String in
          switch shape {
          case .rect: "rect"
          case .polygon: "lasso"
          }
        } ?? NSNull(),
        "busy": session.isBusy,
        "failure": session.failure ?? NSNull(),
      ] as [String: Any]
    } else {
      state["pending_selection"] = NSNull()
    }
    if let frame = create.frameSize { state["frame"] = Self.json(frame) }
    guard create.canvasShowsImage, let image = create.image else { return state }
    let sourceSize = CGSize(width: image.width, height: image.height)
    state["source_step"] = create.imageItem?.id.logicalTime ?? NSNull()
    state["source_step_id"] = create.imageItem?.tensorId ?? NSNull()
    state["source_size"] = Self.json(sourceSize)
    if let placement = create.canvasPlacement {
      let crop = placement.cropRect
      state["region"] = Self.json(crop)
      state["scale"] = (placement.zoom.x + placement.zoom.y) / 2
      state["fitted"] = create.canvas.scale == nil
      state["offset"] = ["x": create.canvas.offset.width, "y": create.canvas.offset.height]
      // Half a pixel of slack for rounding to whole frame pixels.
      state["extends_past_image"] = !CGRect(origin: .zero, size: sourceSize).insetBy(dx: -0.5, dy: -0.5).contains(crop)
    }
    state["mask"] = maskSummary()
    return state
  }

  /// get_canvas_mask's summary, also what set_canvas_mask returns.
  func maskSummary() -> [String: Any] {
    guard let stats = create.canvasMaskStats, let image = create.image else { return ["has_mask": false] }
    return [
      "has_mask": stats.paintedPixels > 0,
      "source_size": Self.json(CGSize(width: image.width, height: image.height)),
      "painted_pixels": stats.paintedPixels,
      "coverage": stats.paintedFraction,
      "bounds": stats.bounds.map(Self.json) ?? NSNull(),
      "coverage_in_region": stats.frameFraction ?? NSNull(),
      // Painted inside the frame, in Edit, for a target that takes masks: what Generate sends.
      "sent_with_next_run": create.runTargetTakesMasks && create.screenFrameHasPaint,
      // Hidden (Show/Hide Mask): kept, but runs go without it.
      "layers_hidden": create.layersHidden,
    ]
  }

  /// The canvas image an agent can work on, or why there isn't one.
  @discardableResult
  func canvasImage() throws -> CGImage {
    if create.canvasClip != nil {
      throw ToolError(
        "The canvas plays a video. Put an image on it with set_canvas_image first. (MiniMax H3 Ref2VA takes a clip as generate's reference_video.)")
    }
    guard create.canvasShowsImage, let image = create.image else {
      throw ToolError(
        create.image != nil
          ? "The canvas shows a run's preview. Wait for it (get_job), or put an image there with set_canvas_image."
          : "The canvas is empty. Call set_canvas_image first.")
    }
    return image
  }

  private func setCanvasImage(_ arguments: [String: Any]) async throws -> [String: Any] {
    let step = try AgentStepName.parse(arguments, "history_step")
    let source = arguments["image"] as? String
    if let blank = arguments["blank"] {
      guard blank as? String == "white" else { throw ToolError("`blank` is \"white\".") }
      guard step == nil, source == nil else { throw ToolError("Pass `blank`, `history_step` or `image`, only one.") }
      create.newSketch()
      var state = canvasState()
      state["mask_restored"] = false
      return try Self.textResult(json: state)
    }
    guard (step == nil) != (source == nil) else {
      throw ToolError("Pass `history_step` (see list_history), `image` (a path or data: URL) or `blank`, only one.")
    }
    if arguments["mask"] != nil, !(arguments["mask"] is Bool) { throw ToolError("`mask` is true or false.") }
    let restoresMask = arguments["mask"] as? Bool ?? true
    if let step {
      let item = try historyImage(step)
      guard await create.placeOnCanvas(item, restoresMask: restoresMask) else {
        throw ToolError("Couldn't read history step \(item.id.logicalTime)'s image.")
      }
    } else if let source {
      create.placeOnCanvas(try Self.loadImage(source))
    }
    var state = canvasState()
    // Placing clears the mask, so any mask now is the step's own, brought back.
    state["mask_restored"] = step != nil && restoresMask && create.canvasMask != nil
    return try Self.textResult(json: state)
  }

  /// A History step that's an image, or why not.
  func historyImage(_ name: AgentStepName, label: String = "history_step") throws -> HistoryItem {
    let item = try resolveStep(name, label: label)
    guard !item.isVideo else { throw ToolError("History step \(item.id.logicalTime) is a video; the canvas mask and region work on images.") }
    return item
  }

  /// A History step's remembered mask and its image's size, or why there's none.
  private func historyMask(_ item: HistoryItem) async throws -> (mask: CanvasMask, size: CGSize) {
    guard create.hasMask(item), let stored = await create.storedMask(of: item) else {
      throw ToolError("History step \(item.id.logicalTime) has no mask (see list_history's has_mask).")
    }
    return stored
  }

  private func setCanvasMask(_ arguments: [String: Any]) async throws -> [String: Any] {
    // Another step's mask is read first: it's in that image's pixels, whatever the canvas holds.
    let fromStep = try AgentStepName.parse(arguments, "from_history_step").map { try historyImage($0, label: "from_history_step") }
    var stored: (mask: CanvasMask, size: CGSize)?
    if let fromStep { stored = try await historyMask(fromStep) }
    // Before reading the mask it builds on: nothing waits after that, so the mask can't land on
    // another image or overwrite an edit made meanwhile.
    await Self.settleUndo()
    let image = try canvasImage()
    let sourceRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let size = "\(image.width)×\(image.height)"
    let clear = arguments["clear"] as? Bool == true
    let invert = arguments["invert"] as? Bool == true
    let mode = arguments["mode"] as? String ?? "replace"
    guard ["replace", "add", "subtract"].contains(mode) else {
      throw ToolError("`mode` is \"replace\" (the default), \"add\" or \"subtract\".")
    }
    let shapes = arguments["shapes"] as? [Any]
    let maskSource = arguments["image"] as? String
    if arguments["shapes"] != nil, shapes == nil { throw ToolError("`shapes` is an array of shapes.") }
    if arguments["hidden"] != nil, !(arguments["hidden"] is Bool) { throw ToolError("`hidden` is true or false.") }
    let hidden = arguments["hidden"] as? Bool
    guard clear || invert || shapes != nil || maskSource != nil || stored != nil || hidden != nil else {
      throw ToolError("Pass `shapes`, `image`, `from_history_step`, `invert`, `clear` or `hidden`.")
    }
    guard create.canEditMask else { throw ToolError(maskUnavailableReason()) }
    if let hidden, !(clear || invert || shapes != nil || maskSource != nil || stored != nil) {
      guard create.canToggleLayers else { throw ToolError("There's no mask or paint to hide or show.") }
      Self.asOneUndoStep { create.setLayersHidden(hidden, undoManager: $0) }
      var result = maskSummary()
      result["layers_hidden"] = create.layersHidden
      return try Self.textResult(json: result)
    }

    let erases = mode == "subtract"
    var strokes: [CanvasMask.Stroke] = []
    var notes: [String] = []
    if let stored, let fromStep {
      let how = CreateModel.MaskApplication(rawValue: mode) ?? .replace
      let fitted = CreateModel.strokes(applying: stored.mask, from: stored.size, to: sourceRect.size, how: how)
      if stored.size != sourceRect.size {
        notes.append("History step \(fromStep.id.logicalTime)'s mask was made on a \(Int(stored.size.width))×\(Int(stored.size.height)) image; it's stretched to fill this \(size) one.")
      }
      if fitted.isEmpty { notes.append("History step \(fromStep.id.logicalTime)'s mask paints nothing on this image.") }
      strokes += fitted
    }
    for (index, entry) in (shapes ?? []).enumerated() {
      guard let shape = entry as? [String: Any] else { throw ToolError("Shape \(index + 1) isn't an object.") }
      let stroke = try Self.stroke(shape, number: index + 1, erases: erases)
      let bounds = stroke.kind == .polygon ? Self.bounds(of: stroke.points) : Self.bounds(of: stroke.points).standardized
      guard bounds.intersects(sourceRect) else {
        throw ToolError("Shape \(index + 1) lies wholly outside the \(size) canvas image (coordinates are its pixels from the top left).")
      }
      strokes.append(stroke)
    }
    if let maskSource {
      let mask = try Self.loadImage(maskSource)
      guard mask.width == image.width, mask.height == image.height else {
        throw ToolError(
          "The mask image is \(mask.width)×\(mask.height), but the canvas image is \(size). Make it that size: white regenerates, black or transparent keeps.")
      }
      if let stroke = CanvasMask.Stroke.bitmap(mask, erases: erases) {
        strokes.append(stroke)
      } else {
        notes.append("The mask image paints nothing (no opaque pixels light enough).")
      }
    }
    // Replacing starts from nothing; only shapes, an image or a step's mask replace (invert alone
    // flips what's there).
    let replaces = clear || (mode == "replace" && (shapes != nil || maskSource != nil || stored != nil))
    let base = replaces ? nil : create.canvasMask
    var mask = base ?? CanvasMask()
    mask.strokes += strokes
    if invert { mask.strokes.append(.invert) }
    // As the canvas's own Invert Mask: flipping a mask that's there paints nothing new, so it's
    // allowed where painting isn't (an older server); anything else paints.
    let invertsExisting = invert && strokes.isEmpty && base != nil
    let paintsNew = strokes.contains { !$0.erases } || (invert && !invertsExisting)
    if paintsNew, !create.canPaintMask {
      throw ToolError(
        "\(create.runTargetServerName ?? "The server") can't take masks: its Atelier is older. Run on this device (Run on in the app), or only clear the mask.")
    }
    Self.asOneUndoStep {
      create.setMask(mask.strokes.isEmpty ? nil : mask, actionName: CreateModel.agentMaskActionName, undoManager: $0)
      if hidden == true {
        create.setLayersHidden(true, undoManager: $0)
        // The step is the mask change, hidden after.
        $0?.setActionName(CreateModel.agentMaskActionName)
      }
    }
    var result = maskSummary()
    result["layers_hidden"] = create.layersHidden
    if !notes.isEmpty { result["notes"] = notes }
    return try Self.textResult(json: result)
  }

  private func setCanvasPaint(_ arguments: [String: Any]) async throws -> [String: Any] {
    await Self.settleUndo()
    let image = try canvasImage()
    let sourceRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let size = "\(image.width)×\(image.height)"
    let clear = arguments["clear"] as? Bool == true
    let fills = arguments["fill_from_mask"] as? Bool == true
    let shapes = arguments["shapes"] as? [Any]
    if arguments["shapes"] != nil, shapes == nil { throw ToolError("`shapes` is an array of shapes.") }
    if arguments["hidden"] != nil, !(arguments["hidden"] is Bool) { throw ToolError("`hidden` is true or false.") }
    let hidden = arguments["hidden"] as? Bool
    guard clear || fills || shapes != nil || hidden != nil else {
      throw ToolError("Pass `shapes`, `fill_from_mask`, `clear` or `hidden`.")
    }
    guard create.canPaintColor else { throw ToolError(maskUnavailableReason()) }
    if let hidden, !(clear || fills || shapes != nil) {
      guard create.canToggleLayers else { throw ToolError("There's no mask or paint to hide or show.") }
      Self.asOneUndoStep { create.setLayersHidden(hidden, undoManager: $0) }
      return try Self.textResult(json: ["layers_hidden": create.layersHidden, "has_paint": create.canvasPaint?.mayHaveColor == true])
    }
    let color = try (arguments["color"] as? String).map { try Self.paintColor($0, what: "`color`") } ?? create.paintColor
    var strokes: [CanvasPaint.Stroke] = []
    for (index, entry) in (shapes ?? []).enumerated() {
      guard let shape = entry as? [String: Any] else { throw ToolError("Shape \(index + 1) isn't an object.") }
      let stroke = try Self.paintStroke(shape, number: index + 1, color: color)
      let bounds = Self.bounds(of: stroke.points).standardized.insetBy(dx: -stroke.radius, dy: -stroke.radius)
      guard bounds.intersects(sourceRect) else {
        throw ToolError("Shape \(index + 1) lies wholly outside the \(size) canvas image (coordinates are its pixels from the top left).")
      }
      strokes.append(stroke)
    }
    if fills {
      guard let mask = create.canvasMask, mask.mayHavePaint,
            let flat = mask.flattenedStroke(width: image.width, height: image.height),
            let fill = CanvasPaint.Stroke.fill(flat, color: color)
      else { throw ToolError("There's no mask to fill. Paint one with set_canvas_mask or auto_mask first.") }
      strokes.append(fill)
    }
    var paint = clear ? CanvasPaint() : create.canvasPaint ?? CanvasPaint()
    paint.strokes += strokes
    Self.asOneUndoStep {
      create.setPaint(paint.strokes.isEmpty ? nil : paint, actionName: CreateModel.agentPaintActionName, undoManager: $0)
      if hidden == true {
        create.setLayersHidden(true, undoManager: $0)
        // The step is the paint change, hidden after.
        $0?.setActionName(CreateModel.agentPaintActionName)
      }
    }
    for used in strokes.compactMap(\.color).reversed() { create.noteRecentPaintColor(used) }
    let shown = create.canvasPaint
    let bounds = shown?.bounds(width: image.width, height: image.height)
    var result: [String: Any] = [
      "has_paint": shown?.mayHaveColor == true && bounds != nil,
      "strokes": shown?.strokes.count ?? 0,
      "bounds": bounds.map(Self.json) ?? NSNull(),
      "layers_hidden": create.layersHidden,
    ]
    if create.paintProblem != nil { result["note"] = create.paintProblem }
    return try Self.textResult(json: result)
  }

  /// A colour as `set_canvas_paint` takes it.
  nonisolated static func paintColor(_ text: String, what: String) throws -> CanvasPaint.Color {
    guard let color = CanvasPaint.Color(hex: text) else { throw ToolError("\(what) is \"#RRGGBB\" or \"#RRGGBBAA\" (got \"\(text)\").") }
    return color
  }

  /// One `set_canvas_paint` shape as a paint stroke.
  nonisolated static func paintStroke(_ shape: [String: Any], number: Int, color: CanvasPaint.Color) throws -> CanvasPaint.Stroke {
    let erases = shape["erase"] as? Bool == true
    let color = try (shape["color"] as? String).map { try paintColor($0, what: "Shape \(number)'s `color`") } ?? color
    if shape["shape"] as? String == "stroke" {
      let points = (shape["points"] as? [Any] ?? []).compactMap { point -> CGPoint? in
        if let pair = point as? [Any], pair.count == 2, let x = double(pair[0]), let y = double(pair[1]) { return CGPoint(x: x, y: y) }
        if let object = point as? [String: Any], let x = double(object["x"]), let y = double(object["y"]) { return CGPoint(x: x, y: y) }
        return nil
      }
      guard !points.isEmpty else { throw ToolError("Shape \(number), a stroke, needs `points`: [x, y] pairs.") }
      let radius = double(shape["radius"]) ?? 8
      guard radius > 0 else { throw ToolError("Shape \(number)'s `radius` must be above 0.") }
      return CanvasPaint.Stroke(kind: erases ? .erase : .brush, points: points, radius: radius, color: erases ? nil : color)
    }
    // The mask's shapes, read the same way, in colour.
    let mask = try stroke(shape, number: number, erases: false)
    if erases {
      // A shape taken away: as a bitmap of its area (`CanvasPaint.Stroke.Kind.erase`).
      // At the shape's own rectangle, not from the image's top left.
      let area = bounds(of: mask.points).standardized.integral
      guard area.width > 0, area.height > 0,
            let flat = CanvasMask(strokes: [mask]).translated(by: CGPoint(x: -area.minX, y: -area.minY))
            .flattenedStroke(width: Int(area.width), height: Int(area.height))
      else { throw ToolError("Shape \(number) covers nothing.") }
      return CanvasPaint.Stroke(kind: .erase, points: [area.origin], bitmap: flat.bitmap)
    }
    switch mask.kind {
    case .rect: return CanvasPaint.Stroke(kind: .rect, points: mask.points, color: color)
    case .ellipse: return CanvasPaint.Stroke(kind: .ellipse, points: mask.points, color: color)
    default: return CanvasPaint.Stroke(kind: .polygon, points: mask.points, color: color)
    }
  }

  /// Why the mask can't change now (`canEditMask` is false with an image on the canvas).
  func maskUnavailableReason() -> String {
    if create.videoModel != nil { return "\(create.selectedModel ?? "This model") makes video, which takes no mask." }
    if create.layout != nil { return "The Layout editor is open over the canvas. Close it with set_create_screen {layout_editor: false}." }
    if create.canvasMode != .edit {
      return "The canvas is in Generate mode, where there's no mask. Call set_create_screen with canvas_mode \"edit\"."
    }
    return "The mask can't change now."
  }

  /// One `set_canvas_mask` shape as a mask stroke.
  nonisolated static func stroke(_ shape: [String: Any], number: Int, erases: Bool) throws -> CanvasMask.Stroke {
    switch shape["shape"] as? String {
    case "rect", "ellipse":
      guard let x = double(shape["x"]), let y = double(shape["y"]), let width = double(shape["width"]),
            let height = double(shape["height"])
      else { throw ToolError("Shape \(number) needs x, y, width and height.") }
      guard width > 0, height > 0 else { throw ToolError("Shape \(number) has no size: width and height must be above 0.") }
      let rect = CGRect(x: x, y: y, width: width, height: height)
      return shape["shape"] as? String == "rect" ? .rect(rect, erases: erases) : .ellipse(in: rect, erases: erases)
    case "polygon":
      let points = (shape["points"] as? [Any] ?? []).compactMap { point -> CGPoint? in
        if let pair = point as? [Any], pair.count == 2, let x = double(pair[0]), let y = double(pair[1]) {
          return CGPoint(x: x, y: y)
        }
        if let object = point as? [String: Any], let x = double(object["x"]), let y = double(object["y"]) {
          return CGPoint(x: x, y: y)
        }
        return nil
      }
      guard points.count >= 3 else { throw ToolError("Shape \(number), a polygon, needs `points` with at least 3 [x, y] pairs.") }
      let bounds = Self.bounds(of: points)
      guard bounds.width > 0, bounds.height > 0 else { throw ToolError("Shape \(number), a polygon, has no area.") }
      return .polygon(points, erases: erases)
    default:
      throw ToolError("Shape \(number)'s `shape` is \"rect\", \"ellipse\" or \"polygon\".")
    }
  }

  nonisolated static func bounds(of points: [CGPoint]) -> CGRect {
    guard let first = points.first else { return .null }
    return points.dropFirst().reduce(CGRect(origin: first, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
  }

  /// auto_mask: a selection by SAM 2.1 or Vision, put into the mask as one undo step.
  private func autoMask(_ arguments: [String: Any]) async throws -> [String: Any] {
    if arguments["text"] != nil || arguments["prompt"] != nil {
      throw ToolError(
        "auto_mask doesn't take a text prompt. Look at the image (get_image) and pass `points` on what you mean, a `box` around it, or `subject: true`.")
    }
    let image = try canvasImage()
    guard create.canEditMask else { throw ToolError(maskUnavailableReason()) }
    let modeName = arguments["mode"] as? String ?? "replace"
    guard let mode = AutoMaskMode(rawValue: modeName) else {
      throw ToolError("`mode` is \"replace\" (the default), \"add\" or \"subtract\".")
    }
    let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let size = "\(image.width)×\(image.height)"
    var points: [SAMSegmenter.Point] = []
    for (index, entry) in (arguments["points"] as? [Any] ?? []).enumerated() {
      guard let point = entry as? [String: Any], let x = Self.double(point["x"]), let y = Self.double(point["y"]) else {
        throw ToolError("Point \(index + 1) needs x and y.")
      }
      let location = CGPoint(x: x, y: y)
      guard imageRect.contains(location) else {
        throw ToolError("Point \(index + 1) is outside the \(size) canvas image (its pixels from the top left).")
      }
      points.append(SAMSegmenter.Point(location: location, positive: point["positive"] as? Bool ?? true))
    }
    // As many as SAM's prompt encoder takes beside the box (`SAMGeometry.promptInputs`): the
    // Select tool drops the earliest past that, which an agent wouldn't see.
    let pointLimit = SAMGeometry.maxPromptPoints - (arguments["box"] == nil ? 0 : 2)
    guard points.count <= pointLimit else {
      throw ToolError(
        "auto_mask takes at most \(pointLimit) points\(arguments["box"] == nil ? "" : " with a box") (\(points.count) given). Use fewer, or select in steps with mode add and subtract.")
    }
    var box: CGRect?
    if let value = arguments["box"] {
      guard let object = value as? [String: Any], let x = Self.double(object["x"]), let y = Self.double(object["y"]),
            let width = Self.double(object["width"]), let height = Self.double(object["height"])
      else { throw ToolError("`box` is {\"x\", \"y\", \"width\", \"height\"} in the canvas image's pixels.") }
      guard width > 0, height > 0 else { throw ToolError("`box` has no size: width and height must be above 0.") }
      let rect = CGRect(x: x, y: y, width: width, height: height).intersection(imageRect)
      guard !rect.isNull, rect.width > 0, rect.height > 0 else {
        throw ToolError("`box` doesn't overlap the \(size) canvas image.")
      }
      box = rect
    }
    let subject = arguments["subject"] as? Bool == true
    if subject {
      guard box == nil, points.count <= 1, points.first?.positive != false else {
        throw ToolError("`subject` takes at most one point, to pick the subject under it, and no box. For points and boxes, leave out `subject` (SAM 2.1).")
      }
    } else if points.isEmpty, box == nil {
      throw ToolError("Pass `points`, a `box`, or `subject: true`.")
    }
    let samSize = try (arguments["size"] as? String).map { name in
      guard let size = SAMFiles.Size(rawValue: name) else { throw ToolError("`size` is \"tiny\", \"small\" or \"large\".") }
      return size
    } ?? create.autoMask.size
    if !subject, SAMFiles.installed(samSize) == nil {
      throw ToolError(
        "SAM 2.1 \(samSize.title) isn't downloaded. Ask the user to download it in Atelier: on the Create screen pick the Select tool (the wand beside Brush and Eraser) and use the download in its bar. Or use `subject: true`, which needs no download.")
    }
    if mode == .subtract {
      guard create.canvasMask != nil else {
        throw ToolError("There's no mask to subtract from. Select with mode replace or add first, or paint one with set_canvas_mask.")
      }
    } else if !create.canPaintMask {
      throw ToolError(
        "\(create.runTargetServerName ?? "The server") can't take masks: its Atelier is older. Run on this device (Run on in the app).")
    }

    let selection: AutoMaskSelection
    var extra: [String: Any] = [:]
    do {
      if subject {
        let (picked, time) = try await create.subjectSelection(at: points.first?.location)
        selection = picked
        extra["decode_ms"] = Self.milliseconds(time)
        extra["encode_ms"] = NSNull()
        extra["score"] = NSNull()
      } else {
        let (picked, result) = try await create.samSelection(SAMSegmenter.Prompt(points: points, box: box), size: samSize)
        selection = picked
        extra["score"] = Double(result.score)
        extra["encode_ms"] = result.encodeTime.map(Self.milliseconds) ?? NSNull()
        extra["decode_ms"] = Self.milliseconds(result.decodeTime)
      }
    } catch let error as SubjectMask.Failure {
      throw ToolError(
        error.localizedDescription + " Try `subject: true` without a point, or select with SAM 2.1 (`points` or a `box`).")
    } catch let error as AutoMaskError {
      throw ToolError(Self.hint(for: error))
    }
    guard selection.selectedPixels > 0 else {
      throw ToolError("Nothing was selected. Try another point, add a box, or use `subject: true`.")
    }
    extra["selected_pixels"] = selection.selectedPixels
    extra["selected_with"] = subject ? "vision" : "sam 2.1 \(samSize.rawValue)"
    // After the selection (which can take seconds), before the mask it builds on is read.
    await Self.settleUndo()
    let committed = Self.asOneUndoStep {
      create.commitAutoMask(selection, mode: mode, actionName: CreateModel.agentMaskActionName, undoManager: $0)
    }
    guard committed else {
      throw ToolError(
        create.image !== selection.image
          ? "The canvas changed while selecting. Call auto_mask again."
          : mode == .subtract ? "There's no mask to subtract from any more."
          : create.canEditMask && !create.canPaintMask
          ? create.runTargetMaskProblem
          ?? "\(create.runTargetServerName ?? "The server") can't take masks: its Atelier is older. Run on this device (Run on in the app)."
          : maskUnavailableReason())
    }
    return try await getCanvasMask(["view": "overlay"], extra: extra)
  }

  static func hint(for error: AutoMaskError) -> String {
    switch error {
    case .notDownloaded(let size):
      "SAM 2.1 \(size.title) isn't downloaded. Ask the user to download it from the Select tool's bar in Atelier, or use `subject: true`."
    case .noMaskToSubtract: "There's no mask to subtract from. Select with mode replace or add first."
    case .imageChanged: "The canvas changed while selecting. Call auto_mask again."
    case .cannotPaint: "The mask can't be changed now: put an image on the canvas with set_canvas_image, in Edit mode, with an image model."
    case .emptyPrompt: "Pass `points`, a `box`, or `subject: true`."
    case .nothingSelected: "Nothing was selected. Try another point, add a box, or use `subject: true`."
    }
  }

  static func milliseconds(_ duration: Duration) -> Double {
    (Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18) * 1000
  }

  /// get_canvas_mask, and auto_mask's answer with its own fields (`extra`) in the summary.
  private func getCanvasMask(_ arguments: [String: Any], extra: [String: Any] = [:]) async throws -> [String: Any] {
    let view = arguments["view"] as? String ?? "overlay"
    guard ["overlay", "mask", "both"].contains(view) else { throw ToolError("`view` is \"overlay\" (the default), \"mask\" or \"both\".") }
    let maxSide = min(max(Self.int(arguments["max_size"]) ?? 1024, 256), 2048)
    let historyStep = try AgentStepName.parse(arguments, "history_step")
    // A step's remembered mask over its own image, with no frame; else the canvas's.
    let image: CGImage
    let mask: CanvasMask?
    var summary: [String: Any]
    if let historyStep {
      let item = try historyImage(historyStep)
      guard let loaded = await create.history.image(for: item) else {
        throw ToolError("Couldn't read history step \(item.id.logicalTime)'s image.")
      }
      image = loaded
      mask = await create.mask(of: item)
      let stats = (mask ?? CanvasMask()).stats(sourceSize: CGSize(width: image.width, height: image.height), placement: nil)
      summary = [
        "history_step": item.id.logicalTime, "step_id": item.tensorId,
        "has_mask": stats.paintedPixels > 0,
        "source_size": Self.json(CGSize(width: image.width, height: image.height)),
        "painted_pixels": stats.paintedPixels,
        "coverage": stats.paintedFraction,
        "bounds": stats.bounds.map(Self.json) ?? NSNull(),
      ]
    } else {
      image = try canvasImage()
      mask = create.canvasMask
      summary = maskSummary()
    }
    let sourceSize = CGSize(width: image.width, height: image.height)
    var views: [(name: String, image: CGImage)] = []
    if view != "mask" {
      let overlay = historyStep == nil
        ? create.canvasMaskOverlay() : CanvasMask.overlay(source: image, mask: mask, placement: nil)
      guard let overlay else { throw ToolError("Couldn't draw the overlay.") }
      views.append(("overlay", overlay))
    }
    if view != "overlay" {
      guard let maskImage = (mask ?? CanvasMask()).image(sourceSize: sourceSize) else { throw ToolError("Couldn't draw the mask.") }
      views.append(("mask", maskImage))
    }
    summary = summary.merging(extra) { _, new in new }
    if let saveTo = arguments["save_to"] as? String {
      var saved: [String: String] = [:]
      for entry in views {
        // Two views to one file name: each gets its own suffix.
        var target = saveTo
        if views.count > 1, !saveTo.hasSuffix("/"), !(saveTo as NSString).pathExtension.isEmpty {
          let path = (saveTo as NSString).deletingPathExtension
          target = "\(path)-\(entry.name).\((saveTo as NSString).pathExtension)"
        }
        let url = try Self.outputURL(target, name: "Canvas \(entry.name == "mask" ? "Mask" : "Overlay")", extension: "png")
        guard let png = ImageTensor.png(entry.image) else { throw ToolError("Couldn't encode the \(entry.name).") }
        try png.write(to: url)
        saved[entry.name] = url.path
      }
      summary["saved"] = saved
    }
    let data = try JSONSerialization.data(withJSONObject: Self.tidy(summary), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    var content: [[String: Any]] = [["type": "text", "text": String(decoding: data, as: UTF8.self)]]
    for entry in views {
      if let preview = Self.jpeg(ImageLoader.fitted(entry.image, maxSide: maxSide)) {
        content.append(["type": "image", "data": preview.base64EncodedString(), "mimeType": "image/jpeg"])
      }
    }
    return ["content": content, "structuredContent": Self.tidy(summary)]
  }

  private func setCanvasRegion(_ arguments: [String: Any]) async throws -> [String: Any] {
    await Self.settleUndo()
    let image = try canvasImage()
    let sourceSize = CGSize(width: image.width, height: image.height)
    let sourceRect = CGRect(origin: .zero, size: sourceSize)
    let regionArgument = arguments["region"]
    let fit = arguments["fit"] as? Bool == true
    let fill = arguments["fill"] as? Bool == true
    let actualSize = arguments["actual_size"] as? Bool == true
    let scale = Self.double(arguments["scale"])
    guard [regionArgument != nil, fit, fill, actualSize, scale != nil].filter(\.self).count == 1 else {
      throw ToolError("Pass one of `region`, `fit`, `fill`, `actual_size` or `scale`.")
    }
    let sizeToRegion = arguments["size_to_region"] as? Bool == true
    if sizeToRegion, fill || actualSize || scale != nil {
      throw ToolError("size_to_region goes with `region` or `fit`, which name the area to size the output to.")
    }
    var result: [String: Any] = [:]
    var notes: [String] = []

    /// Sets the output size to `area`'s shape at about the current pixel count, as one undo step.
    func size(to area: CGSize) {
      guard sizeToRegion, var configuration = create.settings else { return }
      let size = CanvasPlacement.frameSize(
        forRegion: area, pixelCount: Double(configuration.width * configuration.height))
      guard Int(size.width) != configuration.width || Int(size.height) != configuration.height else { return }
      configuration.width = Int(size.width)
      configuration.height = Int(size.height)
      Self.asOneUndoStep { create.replaceSettings(with: configuration, actionName: "Agent Settings", undoManager: $0) }
      notes.append("The output size is now \(configuration.width)×\(configuration.height).")
    }

    if let regionArgument {
      guard let object = regionArgument as? [String: Any], let x = Self.double(object["x"]), let y = Self.double(object["y"]),
            let width = Self.double(object["width"]), let height = Self.double(object["height"])
      else { throw ToolError("`region` is {\"x\", \"y\", \"width\", \"height\"} in the canvas image's pixels.") }
      guard width > 0, height > 0 else { throw ToolError("`region` has no size: width and height must be above 0.") }
      let region = CGRect(x: x, y: y, width: width, height: height)
      guard region.intersects(sourceRect) else {
        throw ToolError("`region` doesn't overlap the \(image.width)×\(image.height) canvas image (its pixels from the top left).")
      }
      size(to: region.size)
      guard let frameSize = create.frameSize else { throw ToolError("The Create screen has no output size yet.") }
      let grown = CanvasPlacement.grown(region, toShapeOf: frameSize)
      let wanted = CanvasPlacement.zoomAndOffset(showing: grown, sourceSize: sourceSize, frameSize: frameSize).scale
      create.showRegion(grown)
      result["requested_region"] = Self.json(region)
      result["grown_region"] = Self.json(grown)
      let clamped = !CanvasState.range.contains(wanted)
      result["clamped"] = clamped
      if clamped {
        notes.append(
          "Showing that region needs a zoom of \(String(format: "%.3g", wanted))×, outside the canvas's 0.05×–32×, so the frame shows `region` instead.")
      }
    } else if fit {
      size(to: sourceSize)
      create.canvas.zoomToFit()
    } else if fill {
      create.zoomCanvasToFill(image)
    } else if actualSize {
      create.canvas.zoom(to: 1)
    } else if let scale {
      guard CanvasState.range.contains(scale) else { throw ToolError("`scale` must be 0.05–32 (frame pixels per image pixel).") }
      var center: CGPoint
      if let crop = create.canvasPlacement?.cropRect { center = CGPoint(x: crop.midX, y: crop.midY) } else {
        center = CGPoint(x: sourceSize.width / 2, y: sourceSize.height / 2)
      }
      if let value = arguments["center"] {
        guard let pair = value as? [Any], pair.count == 2, let x = Self.double(pair[0]), let y = Self.double(pair[1]) else {
          throw ToolError("`center` is [x, y] in the canvas image's pixels.")
        }
        center = CGPoint(x: x, y: y)
      }
      create.canvas.scale = scale
      create.canvas.offset = CanvasPlacement.offset(centering: center, scale: scale, sourceSize: sourceSize)
    }
    let state = canvasState()
    result.merge(state) { _, new in new }
    if state["extends_past_image"] as? Bool == true {
      notes.append("The frame reaches past the image's edges: an Edit run fills in what's outside, and with Merge into Image the image grows to hold it.")
    }
    if let crop = create.canvasPlacement?.cropRect, !crop.intersects(sourceRect) {
      notes.append("The frame shows none of the image.")
    }
    if create.effectiveCanvasMode == .generate {
      notes.append("Runs don't take the canvas now (canvas_mode_in_effect is generate): paint a mask, lower `strength`, or set canvas_mode edit.")
    }
    if !notes.isEmpty { result["notes"] = notes }
    return try Self.textResult(json: result)
  }

  static func json(_ rect: CGRect) -> [String: Any] {
    ["x": Double(rect.minX), "y": Double(rect.minY), "width": Double(rect.width), "height": Double(rect.height)]
  }

  static func json(_ size: CGSize) -> [String: Any] {
    ["width": Int(size.width), "height": Int(size.height)]
  }

  // MARK: - Images

  private func listHistory(_ arguments: [String: Any]) -> [[String: Any]] {
    let limit = max(Self.int(arguments["limit"]) ?? 20, 1)
    return create.history.items.prefix(limit).map { item in
      let sidecar = item.sidecar
      if let reason = item.entryReason {
        var entry: [String: Any] = [
          "history_step": item.id.logicalTime, "step_id": item.tensorId, "kind": "input", "reason": reason.rawValue,
          "has_image": item.hasImage, "width": sidecar.width, "height": sidecar.height,
          "has_mask": item.entryMask?.mayHavePaint == true, "moodboard": item.entryMoodboard.count,
        ]
        // New Sketch's entry: its image is the drawing, strokes baked in.
        if item.isSketch { entry["sketch"] = true }
        return entry
      }
      var entry: [String: Any] = [
        "kind": item.isVideo ? "video" : "image",
        "history_step": item.id.logicalTime, "step_id": item.tensorId, "prompt": Self.shortened(sidecar.prompt),
        "model": sidecar.model, "seed": Int(sidecar.seed), "width": sidecar.width, "height": sidecar.height,
        "rating": create.history.rating(of: item), "video": item.isVideo,
        "has_mask": create.hasMask(item),
        "on_canvas": create.imageItem == item || create.canvasClip == item,
      ]
      entry.merge(Self.videoFields(item)) { _, new in new }
      return entry
    }
  }

  /// A video's length and sound, and for an imported one its own size and name.
  static func videoFields(_ item: HistoryItem) -> [String: Any] {
    guard let clip = item.clip else { return [:] }
    var fields: [String: Any] = [
      "frames": clip.frameCount, "frames_per_second": clip.framesPerSecond,
      "has_audio": clip.audioId != nil || clip.media?.hasAudio == true, "imported": clip.media != nil,
    ]
    if let media = clip.media {
      fields["source_name"] = media.name
      fields["width"] = media.width
      fields["height"] = media.height
    }
    return fields
  }

  /// import_video: a video file on this Mac into the project (`CreateModel.importVideo`'s path,
  /// waited for here).
  private func importVideo(_ arguments: [String: Any]) async throws -> [String: Any] {
    guard !ToolContext.current.isRemote else { throw ToolError(AgentPathGuard.fileMessage) }
    guard let path = arguments["path"] as? String, !path.isEmpty else { throw ToolError("`path` is a video file's path.") }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    guard FileManager.default.fileExists(atPath: url.path) else { throw ToolError("No file at \(url.path).") }
    var after = create.history.currentTensorId
    if let named = try namedStep(arguments, "after_step") { after = named.tensorId }
    let item: HistoryItem
    let project = create.history.project
    let noted = create.statusNote == nil
    if noted { create.statusNote = CreateModel.importingVideoNote }
    defer { if create.statusNote == CreateModel.importingVideoNote { create.statusNote = nil } }
    do {
      item = try await create.history.importVideo(url, name: url.deletingPathExtension().lastPathComponent, after: after)
    } catch {
      throw ToolError("Couldn't import the video: \(error.localizedDescription)")
    }
    var structured: [String: Any] = ["history_step": item.id.logicalTime, "step_id": item.tensorId, "project": project.name]
    structured.merge(Self.videoFields(item)) { _, new in new }
    var text =
      "Imported “\(item.clip?.media?.name ?? url.lastPathComponent)” into “\(project.name)” as history step \(item.id.logicalTime) (step_id \(item.tensorId)): \(item.clip.map(ClipBadge.length) ?? "")."
    // Another project opened meanwhile: the video is in the one it was brought into, not on screen.
    if project === create.history.project {
      create.show(item)
      if create.videoModel?.takesReferences == true { create.canvasMode = .edit }
    } else {
      text += " “\(create.history.project.name)” is open now, so it isn't on the canvas."
    }
    return ["content": [["type": "text", "text": text]], "structuredContent": structured]
  }

  private func getImage(_ arguments: [String: Any]) async throws -> [String: Any] {
    if let fullDetail = arguments["full_detail"], !Self.isBoolean(fullDetail) { throw ToolError("`full_detail` must be true or false.") }
    if let fullSize = arguments["full_size"], !Self.isBoolean(fullSize) { throw ToolError("`full_size` must be true or false.") }
    if arguments["project"] != nil {
      guard arguments["job_id"] != nil else {
        throw ToolError("`project` goes with job_id; history_step, history_step_id and latest are the open project's.")
      }
      guard let name = arguments["project"] as? String, HistoryStore.isValidName(name) else { throw ToolError("`project` is a project name.") }
    }
    let item: HistoryItem?
    var project = create.history.project
    var image: CGImage
    if arguments["job_id"] != nil {
      guard let id = ProjectMapping.validAgentJobID(arguments["job_id"] as? String) else {
        throw ToolError("`job_id` is the job_id generate or edit_image returned, job-<uuid>.")
      }
      let found = try await jobItem(id, hint: arguments["project"] as? String)
      item = found.item
      project = found.project
    } else if let found = try namedStep(arguments, "history_step") {
      item = found
    } else if arguments["latest"] as? Bool == true {
      guard let newest = create.history.items.first(where: { !$0.isEntry }) else { throw ToolError("The project has no images yet.") }
      item = newest
    } else {
      item = create.imageItem ?? create.canvasClip
    }
    var detailSize: CGSize?
    if let item {
      guard item.hasImage else {
        throw ToolError("History step \(item.id.logicalTime) is an input entry with an empty canvas: it has no image.")
      }
      guard let loaded = await project.read({ $0.image(for: item) }) else { throw ToolError("Couldn't read that image.") }
      image = loaded
      if arguments["full_detail"] as? Bool == true, !item.isVideo, let tensorId = item.imageTensorId,
         let full = await create.history.fullDetailImage(tensorId: tensorId, in: project)
      {
        detailSize = CGSize(width: loaded.width, height: loaded.height)
        image = full
      }
    } else {
      guard let canvas = create.image else { throw ToolError("The canvas is empty.") }
      image = canvas
    }

    var text: String
    if let item, item.isSketch {
      text =
        "History step \(item.id.logicalTime) (step_id \(item.tensorId)) in “\(project.name)” is a sketch (New Sketch), \(image.width)×\(image.height), with its strokes baked in. It isn't a run, so it has no prompt or settings."
    } else if let item, let reason = item.entryReason {
      text =
        "History step \(item.id.logicalTime) (step_id \(item.tensorId)) in “\(project.name)” is an input entry (\(reason.rawValue)): the canvas as it was before a run, \(image.width)×\(image.height), with \(item.entryMoodboard.count) moodboard image\(item.entryMoodboard.count == 1 ? "" : "s"). It isn't a run, so it has no prompt or settings."
    } else if let item, let media = item.clip?.media, let clip = item.clip {
      text =
        "History step \(item.id.logicalTime) (step_id \(item.tensorId)) in “\(project.name)” is an imported video, “\(media.name)” (\(media.width)×\(media.height), \(ClipBadge.length(clip))): this is its first frame. It was brought in from outside, so it has no model or settings; MiniMax H3 Ref2VA can take it as generate's reference_video."
    } else if let item {
      let sidecar = item.sidecar
      text =
        "History step \(item.id.logicalTime) (step_id \(item.tensorId)) in “\(project.name)”\(item.isVideo ? " (a video; this is its first frame)" : "").\n"
        + "Model \(sidecar.model), \(sidecar.width)×\(sidecar.height), \(sidecar.steps) steps, "
        + "guidance \(sidecar.guidanceScale), seed \(sidecar.seed).\nPrompt: \(sidecar.prompt)"
      if !sidecar.negativePrompt.isEmpty { text += "\nNegative prompt: \(sidecar.negativePrompt)" }
      if let timings = sidecar.timings { text += "\nTimings: " + timings.lines.joined(separator: "; ") + "." }
      if let detailSize {
        text += "\nAt full detail: \(image.width)×\(image.height) (the image is \(Int(detailSize.width))×\(Int(detailSize.height)))."
      } else if arguments["full_detail"] as? Bool == true {
        text += "\nIt has no finer detail than its own \(image.width)×\(image.height)."
      }
    } else {
      text = "The canvas image (\(image.width)×\(image.height)), not a saved history image: an imported image or a run in progress."
    }
    if let saveTo = arguments["save_to"] as? String {
      let url = try Self.outputURL(
        saveTo, name: item.map { create.history.fileName(for: $0, in: project) } ?? "Canvas", extension: "png")
      let png = try item.map { try HistoryStore.pngData(image, sidecar: $0.sidecar) } ?? ImageTensor.png(image)
      guard let png else { throw ToolError("Couldn't encode the image.") }
      try png.write(to: url)
      text += "\nSaved to \(url.path)."
    }
    var content: [[String: Any]] = [["type": "text", "text": text]]
    if arguments["full_size"] as? Bool == true {
      // The whole image as a PNG, settings embedded for a saved one: what save_to writes, for a
      // client that can't read files here.
      let png = try item.map { try HistoryStore.pngData(image, sidecar: $0.sidecar) } ?? ImageTensor.png(image)
      guard let png else { throw ToolError("Couldn't encode the image.") }
      content.append(["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"])
      return getImageResult(content, item: item, in: project)
    }
    let maxSide = min(max(Self.int(arguments["max_size"]) ?? 1024, 256), 2048)
    if let preview = Self.jpeg(ImageLoader.fitted(image, maxSide: maxSide)) {
      content.append(["type": "image", "data": preview.base64EncodedString(), "mimeType": "image/jpeg"])
    }
    return getImageResult(content, item: item, in: project)
  }

  /// get_image's answer: with a saved step, where it is (project, step and branch), the job that
  /// saved it if an agent's did, its seed, model and size and, for a video, the fields
  /// list_history gives (`videoFields`).
  private func getImageResult(_ content: [[String: Any]], item: HistoryItem?, in project: Project) -> [String: Any] {
    guard let item else { return ["content": content] }
    let sidecar = item.sidecar
    var structured: [String: Any] = [
      "project": project.name, "project_is_open": project === create.history.project,
      "history_step": item.id.logicalTime, "step_id": item.tensorId, "lineage": item.id.lineage,
      "seed": Int(sidecar.seed), "model": sidecar.model, "width": sidecar.width, "height": sidecar.height,
      "video": item.isVideo,
    ]
    if let jobID = sidecar.agentJobID { structured["job_id"] = jobID }
    structured.merge(Self.videoFields(item)) { _, new in new }
    return ["content": content, "structuredContent": structured]
  }

  /// The step the agent job `id` saved and its project. A job still in memory that hasn't saved
  /// one says why; otherwise the projects are searched in `jobSearchOrder`'s order, a closed one
  /// opened as a detached job's is (`HistoryStore.project(named:)`).
  private func jobItem(_ id: String, hint: String?) async throws -> (item: HistoryItem, project: Project) {
    pruneJobs()
    let job = jobs[id]
    if let job {
      guard Self.recordingTools.contains(job.tool) else {
        throw ToolError("\(id) is a \(job.tool) job, which doesn't record its id: only generate and edit_image jobs do. Its get_job result names its history_step.")
      }
      if job.finishedAt == nil { throw ToolError("\(id) is still running; call get_job to wait for it.") }
      if job.wasCancelled { throw ToolError("\(id) was cancelled, so it saved no image.") }
      if let error = job.error {
        throw ToolError("\(id) failed, so it saved no image: " + (ToolContext.current.isRemote ? AgentPathGuard.redactingPaths(error) : error))
      }
    }
    let history = create.history
    let resultProject = (job?.result?["structuredContent"] as? [String: Any])?["project"] as? String
    var searched = Set<String>()
    func search(_ names: [String]) async -> (item: HistoryItem, project: Project)? {
      for name in names where searched.insert(name).inserted {
        // History's list first; before it has loaded, the file.
        if name == history.project.name, let item = history.items.first(where: { $0.sidecar.agentJobID == id }) {
          return (item, history.project)
        }
        guard let project = history.project(named: name) else { continue }
        if let item = await project.read({ $0.item(agentJobID: id) }) { return (item, project) }
      }
      return nil
    }
    // The likely projects before every project's dates are read.
    if let found = await search(Self.jobSearchOrder(resultProject: resultProject, hint: hint, open: history.project.name, projects: [])) {
      return found
    }
    let everyProject = Self.jobSearchOrder(
      resultProject: resultProject, hint: hint, open: history.project.name, projects: await Self.projectWrites())
    if let found = await search(everyProject) { return found }
    throw ToolError(Self.notRecorded(id))
  }

  /// The job tools whose steps record their job's id (`GenerationEngine.Request.agentJobID`, set
  /// by `run`).
  private static let recordingTools: Set<String> = ["generate", "edit_image"]

  private static func notRecorded(_ id: String) -> String {
    "No project has an image saved by \(id). Only generate and edit_image jobs record theirs; see list_jobs."
  }

  /// Where to look for a job's step, each project once: the project its result named, the
  /// caller's `hint`, the open project, then every other project in `projects`, most recently
  /// written first.
  nonisolated static func jobSearchOrder(
    resultProject: String?, hint: String?, open: String, projects: [(name: String, lastWrite: Date)]
  ) -> [String] {
    let others = projects.sorted { $0.lastWrite > $1.lastWrite }.map(\.name)
    var seen = Set<String>()
    return ([resultProject, hint, open].compactMap(\.self) + others).filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// Every project and when it was last written (`HistoryStore.lastWrite(ofProjectAt:)`).
  @concurrent nonisolated static func projectWrites() async -> [(name: String, lastWrite: Date)] {
    let directory = HistoryStore.projectsDirectory
    return HistoryStore.scanProjectNames().map { name in
      (name, HistoryStore.lastWrite(ofProjectAt: directory.appendingPathComponent(name + ".sqlite3")))
    }
  }

  /// match_colors: queues Match Colors to Original as a job like generate's (waiting for it, or
  /// with `background` answering with its id). A step already waiting or being matched with the
  /// same settings isn't queued again, since the result would be the same: the call joins that job
  /// instead.
  private func matchColors(_ arguments: [String: Any], progress: @escaping (Progress) -> Void) async throws -> [String: Any] {
    if let background = arguments["background"], !Self.isBoolean(background) { throw ToolError("`background` must be true or false.") }
    let background = arguments["background"] as? Bool == true
    let item: HistoryItem
    if let found = try namedStep(arguments, "history_step") {
      item = found
    } else {
      guard let onCanvas = create.imageItem else {
        throw ToolError("The canvas doesn't show a saved image. Pass history_step (see list_history).")
      }
      item = onCanvas
    }
    guard !item.isVideo else { throw ToolError("History step \(item.id.logicalTime) is a video; match_colors takes images.") }
    // The original named by the caller, in place of the step's recorded input.
    var original: (item: HistoryItem, tensorId: Int64)?
    if let found = try namedStep(arguments, "original_history_step") {
      guard !found.isVideo, let tensorId = found.imageTensorId else {
        throw ToolError("History step \(found.id.logicalTime) has no image to match to (a video, or an input entry with an empty canvas).")
      }
      guard tensorId != item.tensorId else { throw ToolError("`original_history_step` is the step being matched; name the image it was edited from.") }
      original = (found, tensorId)
    }
    guard original != nil || create.hasOriginal(item) else {
      throw ToolError(
        "History step \(item.id.logicalTime) has no original to match: it wasn't made from the canvas or a moodboard image. Name one with original_history_step.")
    }
    // The two settings there were first, which still set the four: colors by `strength`,
    // lightness by `strength × luminance`.
    var strength = 1.0
    if let given = arguments["strength"] {
      guard !Self.isBoolean(given), let value = (given as? NSNumber)?.doubleValue, (0...1).contains(value) else {
        throw ToolError("`strength` must be a number from 0 to 1.")
      }
      strength = value
    }
    var luminance = 0.0
    if let given = arguments["luminance"] {
      // True or false, as it was before it could be an amount, or how much.
      if Self.isBoolean(given), let value = given as? Bool {
        luminance = value ? 1 : 0
      } else if let value = (given as? NSNumber)?.doubleValue, (0...1).contains(value) {
        luminance = value
      } else {
        throw ToolError("`luminance` must be true or false, or a number from 0 to 1.")
      }
    }
    var options = ColorMatch.Options(strength: strength, luminance: luminance)
    // Each of the four, given by name, wins over them.
    func amount(_ name: String) throws -> Double? {
      guard let given = arguments[name] else { return nil }
      guard !Self.isBoolean(given), let value = (given as? NSNumber)?.doubleValue, (0...1).contains(value) else {
        throw ToolError("`\(name)` must be a number from 0 to 1.")
      }
      return value
    }
    if let value = try amount("tint") { options.tint = value }
    if let value = try amount("saturation") { options.saturation = value }
    if let value = try amount("brightness") { options.brightness = value }
    if let value = try amount("contrast") { options.contrast = value }
    if let given = arguments["unchanged_only"] {
      guard Self.isBoolean(given), let value = given as? Bool else { throw ToolError("`unchanged_only` must be true or false.") }
      options.unchangedOnly = value
    }
    // The mask the match keeps to: the canvas's for the canvas image, else the step's own.
    var mask: CanvasMask?
    if let given = arguments["use_mask"] {
      guard Self.isBoolean(given), let value = given as? Bool else { throw ToolError("`use_mask` must be true or false.") }
      if value {
        let onCanvas = create.imageItem?.tensorId == item.tensorId
        mask = onCanvas ? create.canvasColorMatchMask : ColorMatch.masking(await create.mask(of: item))
        guard mask != nil else {
          throw ToolError("History step \(item.id.logicalTime) has no mask\(onCanvas ? " on the canvas (or it's hidden)" : ""). Paint one with set_canvas_mask, or leave out use_mask.")
        }
      }
    }
    if let given = arguments["mask_compare"] {
      guard let value = given as? String, ["edge", "whole"].contains(value) else { throw ToolError("`mask_compare` must be \"edge\" or \"whole\".") }
      guard mask != nil else { throw ToolError("`mask_compare` needs use_mask true.") }
      options.maskWhole = value == "whole"
    }
    // In whole percents, as the job is queued, so the same settings find the same job below; a
    // mask leaves unchanged_only off, as the job is queued (`CreateModel.colorMatchJob`).
    options = options.snapped
    if mask != nil { options.unchangedOnly = false }
    let project = create.history.project.name
    let match = ColorMatch.Job(
      project: project, sourceTensorId: item.tensorId, options: options, originalTensorId: original?.tensorId, mask: mask)
    // Another call's job for the same step and settings: this call answers with it.
    if let existing = jobs.values.first(where: { $0.finishedAt == nil && $0.colorMatch?.isSameMatch(as: match) == true }) {
      return try await answer(existing, background: background, progress: progress)
    }
    let matchedStep = item.id.logicalTime
    let originalStep = original?.item.id.logicalTime
    return try await startJob(
      tool: "match_colors", label: "Match colors of step \(matchedStep)", colorMatch: match, background: background,
      progress: progress
    ) { [weak self] update in
      guard let self else { throw CancellationError() }
      update(Progress(step: 0, total: nil, message: "Waiting for the current run to finish", isQueued: true))
      // Named as it's called now: a rename while the job waited moved it.
      let (saved, project) = try await self.create.matchColors(forAgent: item, options: options, original: original?.tensorId, mask: mask) { step, message in
        update(Progress(step: step, total: 1_000, message: message))
      }
      // What the saved step records.
      let record = saved.sidecar.colorMatch
      func rounded(_ value: Double) -> Double { (value * 100).rounded() / 100 }
      let used = record?.options ?? options
      // `strength` and `luminance` as the step keeps them for older copies: the colors' amount,
      // and whether the lightness moved.
      var result: [String: Any] = [
        "project": project, "history_step": saved.id.logicalTime, "step_id": saved.tensorId,
        "matched_step": matchedStep, "matched_step_id": item.tensorId,
        "tint": used.tint, "saturation": used.saturation, "brightness": used.brightness, "contrast": used.contrast,
        "unchanged_only": used.unchangedOnly, "strength": used.tint, "luminance": used.matchesLightness,
      ]
      if let original, let originalStep {
        result["original_history_step"] = originalStep
        result["original_step_id"] = original.item.tensorId
      }
      if record?.masked == true {
        result["masked"] = true
        result["mask_compare"] = used.maskWhole ? "whole" : "edge"
      }
      // Only when the unchanged areas were what was measured: not when it fell back to the whole image.
      if let counted = record?.counted { result["unchanged_fraction"] = rounded(counted) }
      if let shift = record?.shift {
        result["delta_a"] = rounded(shift.a)
        result["delta_b"] = rounded(shift.b)
        result["summary"] = shift.summary(masked: record?.masked == true, whole: used.maskWhole)
        if used.matchesLightness { result["delta_l"] = rounded(shift.l) }
      }
      if project != self.create.history.project.name {
        result["note"] = "Saved into “\(project)”, the project the step is in; another project is open now."
      }
      self.lastResult = "Matched colors of step \(matchedStep) in \(project)"
      var answer = try Self.textResult(json: result)
      answer["structuredContent"] = result
      return answer
    }
  }

  // MARK: - Keep Unchanged Pixels

  /// keep_unchanged_pixels: queues Keep Unchanged Pixels as a job like match_colors's (waiting for
  /// it, or with `background` answering with its id). The same step, original and settings
  /// already waiting or running isn't queued again: the call joins that job.
  private func keepUnchangedPixels(_ arguments: [String: Any], progress: @escaping (Progress) -> Void) async throws -> [String: Any] {
    if let background = arguments["background"], !Self.isBoolean(background) { throw ToolError("`background` must be true or false.") }
    let background = arguments["background"] as? Bool == true
    let item: HistoryItem
    if let found = try namedStep(arguments, "history_step") {
      item = found
    } else {
      guard let onCanvas = create.imageItem else {
        throw ToolError("The canvas doesn't show a saved image. Pass history_step (see list_history).")
      }
      item = onCanvas
    }
    let step = item.id.logicalTime
    if let failure = Snapback.unavailable(Snapback.facts(of: item)) {
      throw ToolError("History step \(step): \(failure.localizedDescription)")
    }
    guard let target = create.keepUnchangedTarget(for: item) else {
      throw ToolError("History step \(step): \(Snapback.Failure.noOriginal.localizedDescription)")
    }
    // The original named by the caller, in place of the one the step was made from.
    var original: (item: HistoryItem, tensorId: Int64)?
    if let found = try namedStep(arguments, "original_history_step") {
      guard !found.isVideo, let tensorId = found.imageTensorId else {
        throw ToolError("History step \(found.id.logicalTime) has no image to compare with (a video, or an input entry with an empty canvas).")
      }
      guard tensorId != target.source.imageTensorId, tensorId != item.tensorId else {
        throw ToolError("`original_history_step` is the image being compared; name the image it was edited from.")
      }
      original = (found, tensorId)
    }
    // Whole numbers in range; anything that isn't a finite number is refused, not clamped.
    func whole(_ name: String, _ range: ClosedRange<Int>) throws -> Int? {
      guard let given = arguments[name] else { return nil }
      guard !Self.isBoolean(given), let value = (given as? NSNumber)?.doubleValue, value.isFinite,
            value >= Double(range.lowerBound), value <= Double(range.upperBound)
      else { throw ToolError("`\(name)` must be a number from \(range.lowerBound) to \(range.upperBound).") }
      return Int(value.rounded())
    }
    var options = Snapback.Options()
    if let value = try whole("threshold", Snapback.Options.thresholdRange) { options.changeThreshold = value }
    if let value = try whole("blur", Snapback.Options.blurRange) { options.blur = value }
    if let value = try whole("feather", Snapback.Options.featherRange) { options.feather = value }
    if let given = arguments["shade_match"] {
      guard Self.isBoolean(given), let value = given as? Bool else { throw ToolError("`shade_match` must be true or false.") }
      options.shadeMatch = value
    }
    options = options.snapped
    if let problem = create.keepUnchangedProblem(for: item, options: options, original: original?.tensorId) {
      throw ToolError("History step \(step): \(problem.localizedDescription)")
    }
    guard let job = create.keepUnchangedJob(for: item, options: options, original: original?.tensorId) else {
      throw ToolError("History step \(step): \(Snapback.Failure.noOriginal.localizedDescription)")
    }
    // Asked first: nothing may come between looking for such a job and starting one.
    let mayDrift = original == nil ? await create.keepUnchangedMayDrift(item) : false
    // Another call's job for the same step, original and settings: this call answers with it.
    if let existing = jobs.values.first(where: { $0.finishedAt == nil && $0.snapback?.isSameJob(as: job) == true }) {
      return try await answer(existing, background: background, progress: progress)
    }
    let source = target.source
    let originalStep = original?.item.id.logicalTime
    return try await startJob(
      tool: "keep_unchanged_pixels", label: "Keep unchanged pixels of step \(step)", snapback: job, background: background,
      progress: progress
    ) { [weak self] update in
      guard let self else { throw CancellationError() }
      update(Progress(step: 0, total: nil, message: "Waiting for the current run to finish", isQueued: true))
      // Named as it's called now: a rename while the job waited moved it.
      let (saved, project) = try await self.create.keepUnchanged(forAgent: item, options: options, original: original?.tensorId) { step, message in
        update(Progress(step: step, total: 1_000, message: message))
      }
      let record = saved.sidecar.snapback
      let used = record?.options ?? options
      func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
      var result: [String: Any] = [
        "project": project, "history_step": saved.id.logicalTime, "step_id": saved.tensorId,
        "source_step": source.id.logicalTime, "source_step_id": source.tensorId,
        "threshold": used.changeThreshold, "blur": used.blur, "feather": used.feather, "shade_match": used.shadeMatch,
      ]
      if let original, let originalStep {
        result["original_history_step"] = originalStep
        result["original_step_id"] = original.item.tensorId
      } else if let record, record.originalTensorId == nil {
        result["original"] = "moodboard"
      }
      if let restored = record?.restored { result["restored_fraction"] = rounded(restored) }
      if let changed = record?.changed { result["changed_fraction"] = rounded(changed) }
      if let shift = record?.shift, shift.count == 3 {
        result["shade_shift"] = ["l": rounded(Double(shift[0])), "a": rounded(Double(shift[1])), "b": rounded(Double(shift[2]))]
      }
      if let record { result["summary"] = record.summary }
      var notes: [String] = []
      if mayDrift { notes.append(Snapback.driftNote) }
      if project != self.create.history.project.name {
        notes.append("Saved into “\(project)”, the project the step is in; another project is open now.")
      }
      if !notes.isEmpty { result["note"] = notes.joined(separator: " ") }
      self.lastResult = "Kept unchanged pixels of step \(step) in \(project)"
      var answer = try Self.textResult(json: result)
      answer["structuredContent"] = result
      return answer
    }
  }

  // MARK: - Depth maps

  private func extractDepthMap(_ arguments: [String: Any], progress: @escaping (Progress) -> Void) async throws -> [String: Any] {
    if let background = arguments["background"], !Self.isBoolean(background) { throw ToolError("`background` must be true or false.") }
    let background = arguments["background"] as? Bool == true
    let item: HistoryItem
    if let found = try namedStep(arguments, "history_step") {
      item = found
    } else {
      guard let onCanvas = create.canvasImageStep else {
        throw ToolError("The canvas doesn't show a saved image. Pass history_step (see list_history).")
      }
      item = onCanvas
    }
    guard !item.isVideo else { throw ToolError("History step \(item.id.logicalTime) is a video; extract_depth_map takes images.") }
    guard item.hasImage else { throw ToolError("History step \(item.id.logicalTime) has no image (an input entry with an empty canvas).") }
    // Checked here, not left to the job: the agent hears why at once.
    guard DepthMap.isModelInstalled else {
      throw ToolError(
        "The depth model (Depth Anything v2, \(DepthMap.modelFile), 670 MB) isn't in a models folder. Ask the user to choose Extract Depth Map in Atelier's canvas menu once, which downloads it, then call this again.")
    }
    let depth = create.depthMapJob(for: item)
    // Another call's job for the same image: this call answers with it.
    if let existing = jobs.values.first(where: { $0.finishedAt == nil && $0.depthMap?.isSameJob(as: depth) == true }) {
      return try await answer(existing, background: background, progress: progress)
    }
    let sourceStep = item.id.logicalTime
    return try await startJob(
      tool: "extract_depth_map", label: "Depth map of step \(sourceStep)", depthMap: depth, background: background,
      progress: progress
    ) { [weak self] update in
      guard let self else { throw CancellationError() }
      update(Progress(step: 0, total: nil, message: "Waiting for the current run to finish", isQueued: true))
      // Named as it's called now: a rename while the job waited moved it.
      let (saved, project) = try await self.create.depthMap(forAgent: item) { step, message in
        update(Progress(step: step, total: 1_000, message: message))
      }
      var result: [String: Any] = [
        "project": project, "history_step": saved.id.logicalTime, "step_id": saved.tensorId,
        "source_step": sourceStep, "source_step_id": item.tensorId, "width": saved.sidecar.width, "height": saved.sidecar.height, "model": saved.sidecar.depthMap?.model ?? DepthMap.modelFile,
      ]
      if project != self.create.history.project.name {
        result["note"] = "Saved into “\(project)”, the project the step is in; another project is open now."
      }
      self.lastResult = "Made a depth map of step \(sourceStep) in \(project)"
      var answer = try Self.textResult(json: result)
      answer["structuredContent"] = result
      return answer
    }
  }

  // MARK: - Edit screen looks

  /// The grain profile library, the Edit screen's (`EditModel.profiles`, handed over by the app
  /// and by checks): in a scripted run its temporary folder, so a check never reads or writes
  /// the user's library.
  var grainProfiles: GrainProfileStore {
    if let store = injectedGrainProfiles { return store }
    let store = GrainProfileStore()
    injectedGrainProfiles = store
    return store
  }

  /// How the open project's steps are found by what an agent names them (`AgentStepLookup`).
  var stepLookup: AgentStepLookup {
    let history = create.history
    return AgentStepLookup(
      items: history.items, projectName: history.project.name,
      onCanvas: Set([create.imageItem, create.canvasSketchItem, create.canvasClip].compactMap { $0?.tensorId }),
      currentLine: Set(history.currentLineage.map(\.tensorId)))
  }

  /// The step of the open project `name` names; `label` is the number's argument.
  func resolveStep(_ name: AgentStepName, label: String = "history_step") throws -> HistoryItem {
    try stepLookup.resolve(name, label: label)
  }

  /// The step `object[key]` (a number) or `object[key_id]` (a step_id) names in the open project,
  /// nil when neither is given.
  func namedStep(_ object: [String: Any]?, _ key: String, label: String? = nil) throws -> HistoryItem? {
    try AgentStepName.parse(object, key, label: label).map { try resolveStep($0, label: label ?? key) }
  }

  /// A history step of the current project named by `key` or its step_id, else the canvas's step.
  private func historyItem(_ object: [String: Any]?, _ key: String = "history_step", label: String? = nil, canvas: Bool = true) throws
    -> HistoryItem
  {
    if let found = try namedStep(object, key, label: label) { return found }
    // A sketch on the canvas too: it's an entry, which `imageItem` leaves out.
    guard canvas, let onCanvas = create.imageItem ?? create.canvasSketchItem else {
      throw ToolError("The canvas doesn't show a saved image. Pass \(label ?? key) (see list_history).")
    }
    return onCanvas
  }

  /// An image to measure as a reference: a file (`arguments[pathName]`) or a step of the current
  /// project (`arguments[stepName]` or its step_id).
  private func referenceImage(_ arguments: [String: Any], pathName: String, stepName: String) async throws -> (
    image: CGImage, name: String, tensorId: Int64?
  )? {
    let path = arguments[pathName].flatMap { $0 is NSNull ? nil : $0 }
    let step = try AgentStepName.parse(arguments, stepName)
    if path != nil, step != nil {
      throw ToolError("Pass `\(pathName)` or `\(stepName)` (or `\(AgentStepName.idKey(stepName))`), not both.")
    }
    if let path {
      guard let path = path as? String, !path.isEmpty else { throw ToolError("`\(pathName)` is an image file's path.") }
      let image = try Self.loadImage(path)
      return (image, URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, nil)
    }
    guard let step else { return nil }
    let item = try resolveStep(step, label: stepName)
    // A sketch with its strokes (`Project.image(for:)`), kept as an image: its tensor is the blank base.
    guard !item.isVideo, let tensorId = item.imageTensorId,
          let image = await create.history.project.read({ $0.image(for: item) })
    else { throw ToolError("History step \(item.id.logicalTime) has no image to measure (a video, or an input entry with an empty canvas).") }
    return (image, "Step \(item.id.logicalTime)", item.isSketch ? nil : tensorId)
  }

  /// A profile by library name or from a file.
  private func grainProfile(name: Any?, path: Any?) throws -> GrainProfile? {
    if name != nil, path != nil { throw ToolError("Pass `profile` or `profile_path`, not both.") }
    if let name {
      guard let name = name as? String, !name.isEmpty else { throw ToolError("`profile` is a profile name from list_grain_profiles.") }
      grainProfiles.reload()
      guard let found = grainProfiles.profile(named: name) else {
        let names = grainProfiles.profiles.map(\.name)
        throw ToolError("No grain profile “\(name)” in the library. \(names.isEmpty ? "The library is empty." : "It has: \(names.joined(separator: ", ")).")"
          + (grainProfiles.unreadable.isEmpty
            ? "" : " Files that couldn't be read: \(grainProfiles.unreadable.map { "\($0.file) (\($0.reason))" }.joined(separator: ", "))."))
      }
      return found
    }
    if let path {
      guard let path = path as? String, !path.isEmpty else { throw ToolError("`profile_path` is a .grain.json file's path.") }
      let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
      do {
        return try GrainProfile.load(from: url)
      } catch {
        throw ToolError("Couldn't read a grain profile at \(url.path): \(error.localizedDescription)")
      }
    }
    return nil
  }

  /// The keys each `options` section takes, with how each is checked. grain.py's other flat
  /// names (`blur`, `motion`, `angle`, `colour`, `tint`, `expo`) are also taken inside `grain`,
  /// where its settings dict has them, and moved to the section that holds them here.
  nonisolated enum LookKey {
    case number(ClosedRange<Double>), integer, choice([String])
  }

  nonisolated static let lookKeys: [String: [String: LookKey]] = [
    "match": [
      "target": .choice(EditOptions.Match.Target.allCases.map(\.rawValue)), "tint": .number(0...1), "saturation": .number(0...1),
      "brightness": .number(0...1), "contrast": .number(0...1), "colour": .number(EditOptions.nonNegative),
    ],
    "histogram": ["amount": .number(0...1), "space": .choice(EditOptions.Histogram.Space.allCases.map(\.rawValue))],
    "grade": [
      "exposure": .number(EditOptions.unbounded), "brightness": .number(-1...1), "highlights": .number(-1...1), "shadows": .number(-1...1),
      "temperature": .number(EditOptions.Grade.temperatureRange),
      "tint": .number(EditOptions.unbounded), "contrast": .number(-1...1), "saturation": .number(-1...1), "vibrance": .number(-1...1),
    ],
    "lut": ["strength": .number(0...1)],
    "halation": [
      "amount": .number(0...1), "threshold": .number(0...1), "radius": .number(EditOptions.Halation.radiusRange), "warmth": .number(0...1),
    ],
    "lens": ["motion": .number(EditOptions.nonNegative), "angle": .number(EditOptions.unbounded), "blur": .number(EditOptions.nonNegative)],
    "vignette": ["amount": .number(-1...1), "size": .number(0...1), "softness": .number(0...1)],
    "grain": [
      "lum": .number(EditOptions.nonNegative), "size": .number(EditOptions.Grain.smallestSize...EditOptions.largest),
      "chroma": .number(EditOptions.nonNegative), "csize": .number(EditOptions.Grain.smallestSize...EditOptions.largest),
      "real": .number(EditOptions.nonNegative), "seed": .integer,
    ],
  ]

  /// grain.py's flat names that aren't grain settings here, and where they go.
  nonisolated static let grainPyAliases: [String: (section: String, key: String)] = [
    "blur": ("lens", "blur"), "motion": ("lens", "motion"), "angle": ("lens", "angle"),
    "colour": ("match", "colour"), "tint": ("grade", "tint"), "expo": ("grade", "exposure"),
  ]

  /// `options` checked key by key (a wrong name or value is an error, not ignored as decoding
  /// would), grain.py's flat names moved to their sections, and laid over `base`. `off`, beside
  /// the sections, is the stages to turn off (`EditOptions.Stage`'s names), replacing the base's:
  /// `[]` turns every stage on. `look_off`, a boolean, is the whole look off (`lookOff`), `off`
  /// left as it is; missing keeps the base's.
  nonisolated static func lookOptions(_ value: Any?, over base: EditOptions) throws -> EditOptions {
    guard let value else { return base }
    let sectionNames = (lookKeys.keys.sorted() + ["off", "look_off"]).joined(separator: ", ")
    guard var sections = value as? [String: Any] else { throw ToolError("`options` is an object of sections: \(sectionNames).") }
    let stageNames = EditOptions.Stage.allCases.map(\.rawValue)
    var off: Set<EditOptions.Stage>?
    if let given = sections.removeValue(forKey: "off") {
      guard let names = given as? [Any], names.allSatisfy({ $0 is String }) else {
        throw ToolError("`options.off` is an array of stage names: \(stageNames.joined(separator: ", ")).")
      }
      var stages = Set<EditOptions.Stage>()
      for case let name as String in names {
        guard let stage = EditOptions.Stage(rawValue: name) else {
          throw ToolError("`options.off` has `\(name)`, which isn't a stage. Stages: \(stageNames.joined(separator: ", ")).")
        }
        stages.insert(stage)
      }
      off = stages
    }
    var lookOff: Bool?
    if let given = sections.removeValue(forKey: "look_off") {
      guard isBoolean(given), let flag = given as? Bool else { throw ToolError("`options.look_off` is true or false.") }
      lookOff = flag
    }
    if var grain = sections["grain"] as? [String: Any] {
      for (alias, target) in grainPyAliases {
        guard let moved = grain.removeValue(forKey: alias) else { continue }
        var section = sections[target.section] as? [String: Any] ?? [:]
        if let given = section[target.key], (given as? NSNumber)?.doubleValue != (moved as? NSNumber)?.doubleValue {
          throw ToolError("`options.grain.\(alias)` and `options.\(target.section).\(target.key)` are the same setting; pass one.")
        }
        section[target.key] = moved
        sections[target.section] = section
      }
      sections["grain"] = grain
    }
    for (name, section) in sections {
      guard let keys = lookKeys[name] else {
        throw ToolError("`options.\(name)` isn't a section. Sections: \(sectionNames).")
      }
      guard let section = section as? [String: Any] else { throw ToolError("`options.\(name)` is an object.") }
      for (key, value) in section {
        guard let kind = keys[key] else {
          let extra = name == "grain" ? ", or grain.py's \(grainPyAliases.keys.sorted().joined(separator: ", "))" : ""
          if name == "lut", key == "name" || key == "digest" { throw ToolError("Choose a LUT with `lut` or `lut_path`; `options.lut` takes only strength.") }
          throw ToolError("`options.\(name)` has no `\(key)`. It takes \(keys.keys.sorted().joined(separator: ", "))\(extra).")
        }
        switch kind {
        case .number(let range):
          guard !isBoolean(value), let number = (value as? NSNumber)?.doubleValue, number.isFinite else {
            throw ToolError("`options.\(name).\(key)` must be a number.")
          }
          guard range.contains(number) else {
            let low = range.lowerBound.isFinite ? "\(range.lowerBound)" : nil
            let high = range.upperBound.isFinite ? "\(range.upperBound)" : nil
            let bounds = [low.map { "at least \($0)" }, high.map { "at most \($0)" }].compactMap(\.self).joined(separator: " and ")
            throw ToolError("`options.\(name).\(key)` must be \(bounds).")
          }
        case .integer:
          guard !isBoolean(value), let number = (value as? NSNumber)?.doubleValue, number.rounded() == number, abs(number) < 1e15 else {
            throw ToolError("`options.\(name).\(key)` must be a whole number.")
          }
        case .choice(let choices):
          guard let text = value as? String, choices.contains(text) else {
            throw ToolError("`options.\(name).\(key)` must be one of \(choices.joined(separator: ", ")).")
          }
        }
      }
    }
    let data = try JSONSerialization.data(withJSONObject: sections)
    var options = try EditOptions.decoded(from: data, over: base)
    if let off { options.off = off }
    if let lookOff { options.lookOff = lookOff }
    return options
  }

  /// A look's options as JSON, for answers, by the names `options` takes (`look_off`).
  static func lookJSON(_ options: EditOptions) -> Any {
    let object = jsonObject(try? JSONEncoder().encode(options))
    guard var sections = object as? [String: Any], let lookOff = sections.removeValue(forKey: "lookOff") else { return object }
    sections["look_off"] = lookOff
    return sections
  }

  /// A JSON number, or null for one that isn't a number (an unmeasured statistic).
  nonisolated static func finite(_ values: [Double]) -> [Any] {
    values.map { $0.isFinite ? (($0 * 10_000).rounded() / 10_000) as Any : NSNull() }
  }

  /// grain.py `--match`'s printed lines for a Match Reference: what it fitted, then the
  /// reference's grain shape and colour blotches beside the fitted grain's.
  nonisolated static func grainPyReport(_ match: Grain.Match) -> String {
    func list(_ values: [Double]) -> String { "[" + values.map { String(format: "%.2f", $0) }.joined(separator: ", ") + "]" }
    return """
    matched: grain \(match.lum), size \(match.size)x, colour noise \(match.chroma), colour size \(match.csize)x, brightness curve \(list(match.curve))
      grain shape (1/2/4 px)      ref \(list(match.reference.yAC))  ours \(list(match.ours.luma.yAC))
      colour blotches (1/2/4/8 px) ref \(list(match.reference.cAC))  ours \(list(match.ours.colour.cAC))
    """
  }

  /// What Match Reference finds in `image`, measured off the main actor: grain.py's fit and the
  /// statistics behind it, and the reference's RGB statistics. Nil when it has no flat,
  /// mid-bright area to measure grain on.
  @concurrent nonisolated static func grainMatch(of image: CGImage) async -> (match: Grain.Match, stats: GrainProfile.ChannelStats)? {
    guard let planes = EditPipeline.Planes(image), let match = Grain.matchReference(planes) else { return nil }
    return (match, Grain.channelStats(planes))
  }

  /// A Match Reference's answer: the settings it sets (grain.py's names) and the statistics.
  nonisolated static func matchReportJSON(_ match: Grain.Match, stats: GrainProfile.ChannelStats, width: Int, height: Int) -> [String: Any] {
    [
      "settings": ["lum": match.lum, "size": match.size, "chroma": match.chroma, "csize": match.csize, "colour": 0.6],
      "brightness_curve": finite(match.curve),
      "reference": [
        "width": width, "height": height, "grain_shape": finite(match.reference.yAC), "colour_blotches": finite(match.reference.cAC),
        "colour_blotch_strength": finite([match.reference.cSD])[0], "band_noise": finite(match.reference.curve),
        "rgb_mean": finite(stats.m), "rgb_std": finite(stats.s),
      ],
      "ours": ["grain_shape": finite(match.ours.luma.yAC), "colour_blotches": finite(match.ours.colour.cAC)],
      "report": grainPyReport(match),
    ]
  }

  /// A profile for list_grain_profiles: its name, where it came from, and its settings; with a
  /// whole look, the look by the names `options` takes, and its LUT and reference by name, never
  /// their data.
  static func profileSummary(_ profile: GrainProfile) -> [String: Any] {
    let s = profile.settings
    var summary: [String: Any] = [
      "name": profile.name, "ref_width": profile.refWidth,
      "settings": [
        "blur": s.blur, "motion": s.motion, "angle": s.angle, "lum": s.lum, "chroma": s.chroma, "size": s.size, "csize": s.csize,
        "colour": s.colour, "tint": s.tint, "expo": s.expo, "real": s.real,
      ],
      "has_ref_stats": profile.refStats != nil, "real_noise_patches": profile.real?.count ?? 0,
      "summary": "grain \(s.lum) at size \(s.size)x, colour noise \(s.chroma) at \(s.csize)x, blur \(s.blur)"
        + (s.motion > 1 ? ", smear \(s.motion) px at \(s.angle)°" : "") + (s.colour > 0 ? ", colour \(s.colour)" : "")
        + (s.real > 0 ? ", real noise \(s.real)" : "") + (s.expo != 0 ? ", exposure \(s.expo)" : "") + (s.tint != 0 ? ", tint \(s.tint)" : "")
        + lookSummary(profile.look),
      "whole_look": profile.look != nil,
    ]
    if let look = profile.look {
      if look.isNewer { summary["newer_version"] = true }
      if var sections = lookJSON(look.options) as? [String: Any] {
        var grain = sections["grain"] as? [String: Any]
        grain?["seed"] = nil
        sections["grain"] = grain
        sections["lut"] = ["strength": look.options.lut.strength]
        summary["look"] = sections
      }
      if let lut = look.lut {
        summary["lut"] = [
          "name": lut.name, "size": lut.size, "strength": look.options.lut.strength, "built_in": BuiltInLUTs.name(of: lut) != nil,
        ] as [String: Any]
      }
      if let reference = look.reference { summary["reference"] = reference.name }
    }
    if let source = profile.source { summary["source"] = source }
    if let created = profile.created { summary["created"] = created }
    if let curve = profile.curve { summary["curve"] = finite(curve) }
    return summary
  }

  /// The rest of a whole look in a few words, for `profileSummary`'s line: what it has beyond
  /// grain.py's settings, and the sections turned off.
  private static func lookSummary(_ look: GrainProfile.Look?) -> String {
    guard let look else { return "" }
    let options = look.options
    var grade = options.grade
    grade.exposure = 0
    grade.tint = 0
    var parts: [String] = []
    if options.match.matchesLab || !options.histogram.isIdentity {
      parts.append("matched to \(look.reference.map { "“\($0.name)”" } ?? "the step's input")")
    }
    if !grade.isIdentity { parts.append("a grade") }
    if let lut = look.lut { parts.append("LUT \(lut.name) at \(options.lut.strength)") }
    if !options.halation.isIdentity { parts.append("halation \(options.halation.amount)") }
    if !options.vignette.isIdentity { parts.append("vignette \(options.vignette.amount)") }
    if !options.off.isEmpty { parts.append("off: \(options.off.sorted().map(\.rawValue).joined(separator: " "))") }
    return parts.map { ", " + $0 }.joined()
  }

  private func listGrainProfiles() -> [String: Any] {
    grainProfiles.reload()
    var listing: [String: Any] = ["profiles": grainProfiles.profiles.map(Self.profileSummary)]
    if !grainProfiles.unreadable.isEmpty {
      listing["unreadable"] = grainProfiles.unreadable.map { ["file": $0.file, "reason": $0.reason] }
    }
    // Another device can't open the folder.
    if !ToolContext.current.isRemote { listing["folder"] = grainProfiles.directory.path }
    return listing
  }

  // MARK: - Skills

  /// list_skills: what skills/list serves, for clients that only call tools.
  private func listSkills() async -> [String: Any] {
    let served = await skills?.current() ?? []
    return [
      "skills": served.map { skill in
        [
          "name": skill.name, "description": skill.summary ?? "", "uri": skill.uri,
          "origin": skill.origin == .builtIn ? "built_in" : "user",
          "files": skill.files.map { ["path": $0.relPath, "size": $0.size] },
        ] as [String: Any]
      }
    ]
  }

  /// read_skill: one served file's text, as resources/read would give it.
  private func readSkill(_ arguments: [String: Any]) async throws -> [String: Any] {
    guard let name = arguments["name"] as? String, !name.isEmpty else { throw ToolError("`name` is a skill's name from list_skills.") }
    let path = arguments["path"] as? String ?? SkillScanner.skillFileName
    guard let skills, let skill = await skills.current().first(where: { $0.name == name }) else {
      throw ToolError("No skill named “\(name)” is shared. See list_skills.")
    }
    let uri = SkillURI.make(skill: skill.name, path: path)
    guard skill.file(path) != nil, let (file, data) = try await skills.read(uri: uri) else {
      throw ToolError("“\(name)” has no file \(path). See list_skills for its files.")
    }
    guard let text = SkillScanner.text(data, mimeType: file.mimeType) else {
      let size = ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file)
      return Self.textResult("\(path) isn't text (\(file.mimeType), \(size)). resources/read at \(uri) gives its bytes.")
    }
    return Self.textResult(text)
  }

  /// measure_reference: Match Reference's measuring alone, nothing rendered or queued.
  private func measureReference(_ arguments: [String: Any]) async throws -> [String: Any] {
    guard let reference = try await referenceImage(arguments, pathName: "path", stepName: "history_step")
    else { throw ToolError("Pass `path` (an image file) or `history_step`.") }
    guard let measured = await Self.grainMatch(of: reference.image) else {
      throw ToolError("“\(reference.name)” has no flat, mid-bright area to measure its grain on.")
    }
    var result = Self.matchReportJSON(measured.match, stats: measured.stats, width: reference.image.width, height: reference.image.height)
    result["name"] = reference.name
    var answer = try Self.textResult(json: result)
    answer["structuredContent"] = Self.tidy(result)
    return answer
  }

  /// edit_image_look: an Edit screen look rendered at full size and saved as a step after its
  /// source, as Save to History does, through the same job (`CreateModel.queueEdit`). Like the
  /// screen it's non-destructive: an edited step goes back to its source, starting from the look
  /// it records. The look's layers go on in the order the screen's controls would put them:
  /// that base (or no change), the profile (or Match Reference's), the LUT, the reference, then
  /// `options`, so what a call passes wins over its profile. A profile holding a whole look
  /// replaces the base's rather than going over it (`GrainProfile.applied(to:context:)`, as on the
  /// screen). The Edit screen itself is left as it is.
  ///
  /// The base keeps the step's crop and Heal strokes (its record's), so a new look never silently
  /// drops them. `crop_image` comes through here with `crop`, `heal_image` with `heal`: the change
  /// each makes, worked out against the source's size.
  func editImageLook(
    _ arguments: [String: Any], crop cropChange: CropArguments.Change? = nil, heal healChange: HealArguments.Change? = nil,
    progress: @escaping (Progress) -> Void
  ) async throws -> [String: Any] {
    let tool = healChange != nil ? "heal_image" : cropChange != nil ? "crop_image" : "edit_image_look"
    if let background = arguments["background"], !Self.isBoolean(background) { throw ToolError("`background` must be true or false.") }
    let background = arguments["background"] as? Bool == true
    if let given = arguments["match_reference"], !Self.isBoolean(given) { throw ToolError("`match_reference` must be true or false.") }
    let matchesReference = arguments["match_reference"] as? Bool == true
    let saving = try Self.profileDestination(arguments)
    let given = try historyItem(arguments)
    guard !given.isVideo, given.hasImage else {
      throw ToolError("History step \(given.id.logicalTime) is \(given.isVideo ? "a video" : "an input entry with an empty canvas"); \(tool) takes images.")
    }
    let project = create.history.project
    var notes: [String] = []
    var crop: Edit.Crop?
    var heal = Edit.HealStrokes.empty

    // The base: an edited step's own look, on its source.
    var source = given
    var options = EditOptions.identity
    var context = EditPipeline.Context.empty
    var profileName: String?
    /// The reference photo the profile was measured from, which one saved from it keeps.
    var profileSource: String?
    var referenceName: String?
    var referenceTensorId: Int64?
    /// What the context's Lab statistics and histograms were measured from.
    var measuredTarget: EditOptions.Match.Target?
    if let record = given.sidecar.edit {
      if let found = EditModel.reopening(record, in: create.history.tree) {
        source = found
        options = record.options
        crop = record.crop
        profileName = record.profileName
        referenceName = record.referenceName
        referenceTensorId = record.referenceTensorId
        // Each piece of data on its own: only the setting whose data is gone goes off.
        let data = await project.read { $0.editData(for: record) }
        let lost = record.lost(data.missing)
        context = record.context(with: data.blobs)
        // Its strokes, when they're still in the project (`lost` notes them when they're not).
        heal = record.retouch(with: data.blobs).heal
        options = record.options(without: lost)
        if let note = lost.note("Step \(given.id.logicalTime)'s") { notes.append(note) }
        // A match to the original whose stored histograms are gone measures the original again.
        let remeasure = record.options.match.target == .original && data.missing.contains(.referenceHistogram)
        if !remeasure, context.referenceLab != nil || context.referenceHistogram != nil { measuredTarget = record.options.match.target }
      } else {
        notes.append("The image step \(given.id.logicalTime) was edited from is no longer in the project, so the edit itself is the source.")
      }
    }

    if matchesReference, arguments["profile"] != nil || arguments["profile_path"] != nil {
      throw ToolError("Pass `profile`/`profile_path` or `match_reference`, not both: Match Reference makes the profile.")
    }
    /// The profile matches to the step's input, which the call itself didn't ask for.
    var profileMatchesInput = false
    if let profile = try grainProfile(name: arguments["profile"], path: arguments["profile_path"]) {
      (options, context) = profile.applied(to: options, context: context)
      profileName = profile.name
      profileSource = profile.source
      if let note = profile.newerNote { notes.append(note) }
      if let look = profile.look {
        referenceName = look.reference?.name
        referenceTensorId = nil
        if options.match.target == .reference { measuredTarget = look.reference == nil ? nil : .reference }
        profileMatchesInput = options.match.target == .original && !Self.asksToMatch(arguments["options"])
      }
    }
    if arguments["lut"] != nil, arguments["lut_path"] != nil {
      throw ToolError("Pass `lut` (a built-in) or `lut_path` (a .cube file), not both.")
    }
    if let name = arguments["lut"] {
      guard let name = name as? String, let table = BuiltInLUTs.table(name) else {
        throw ToolError("`lut` names a built-in LUT: one of \(BuiltInLUTs.names.joined(separator: ", ")).")
      }
      context.lut = table
      options.lut = EditOptions.LUTRef(name: table.name, digest: table.digest, strength: 1)
    }
    if let path = arguments["lut_path"] {
      guard let path = path as? String, !path.isEmpty else { throw ToolError("`lut_path` is a .cube file's path.") }
      let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
      let table: Edit.LUTTable
      do {
        table = try CubeLUT.read(contentsOf: url)
      } catch {
        throw ToolError("Couldn't read a .cube LUT at \(url.path): \(error.localizedDescription)")
      }
      context.lut = table
      options.lut = EditOptions.LUTRef(name: table.name, digest: table.digest, strength: 1)
    }
    var report: [String: Any]?
    let reference = try await referenceImage(arguments, pathName: "reference_path", stepName: "reference_history_step")
    if let reference {
      progress(Progress(step: 0, total: nil, message: "Measuring the reference", isQueued: true))
      guard let measured = try await EditPipeline.measureReference(reference.image, name: reference.name, source: reference.name, profile: matchesReference)
      else { throw ToolError("The reference couldn't be read.") }
      context.referenceLab = measured.lab
      context.referenceHistogram = measured.histogram
      measuredTarget = .reference
      options.match.target = .reference
      referenceName = reference.name
      referenceTensorId = reference.tensorId
      if matchesReference {
        guard let made = measured.profile, let match = measured.match, let stats = made.refStats else {
          throw ToolError("“\(reference.name)” has no flat, mid-bright area to measure its grain on, so match_reference can't fit grain to it.")
        }
        (options, context) = made.applied(to: options, context: context)
        profileName = made.name
        profileSource = made.source
        report = Self.matchReportJSON(match, stats: stats, width: reference.image.width, height: reference.image.height)
      }
    } else if matchesReference {
      throw ToolError("`match_reference` measures a reference: pass `reference_path` or `reference_history_step`.")
    }
    options = try Self.lookOptions(arguments["options"], over: options).snapped
    // What a profile keeps: the look as asked for, a match this step has no input for included.
    let look = options

    // The match target's measurements: the original's, measured now, or none. What a stage
    // that's off needs isn't asked for: it doesn't render, and the screen measures the
    // original again when the step opens.
    var active = options.rendered
    var needsTarget = active.match.matchesLab || !active.histogram.isIdentity
    if options.match.target != measuredTarget {
      context.referenceLab = nil
      context.referenceHistogram = nil
      if options.match.target == .original, needsTarget {
        // The step's input only, as the screen's "Step's Input": a step made from no image has none.
        if let found = await create.originalImage(for: source, in: project)?.image {
          if let measured = try await EditPipeline.measureReference(found, name: "Step's Input", profile: false) {
            context.referenceLab = measured.lab
            context.referenceHistogram = measured.histogram
          }
        } else if profileMatchesInput {
          options.match = EditOptions.Match(target: .original, colour: options.match.colour)
          options.histogram.amount = 0
          active = options.rendered
          needsTarget = false
          notes.append(GrainProfile.noInputNote("step \(source.id.logicalTime)"))
        } else {
          throw ToolError("Step \(source.id.logicalTime) has no input image to match to (it wasn't made from an image). Set options.match.target to reference and pass a reference.")
        }
      }
    }
    if options.match.target == .original {
      referenceName = nil
      referenceTensorId = nil
    }
    if needsTarget, context.referenceLab == nil {
      throw ToolError("options.match tint/saturation/brightness/contrast and options.histogram need a reference to match to: pass reference_path or reference_history_step, or set options.match.target to original.")
    }
    if active.match.colour > 0, context.refStats == nil {
      throw ToolError("options.match.colour matches the profile's reference colors: it needs `profile`, `profile_path` or `match_reference`.")
    }
    if active.grain.real > 0, context.realNoise == nil {
      throw ToolError("options.grain.real adds the profile's real noise: it needs a profile with real noise (`profile`, `profile_path` or `match_reference`).")
    }
    if active.lut.name != nil, context.lut == nil {
      throw ToolError("The look names a LUT whose table isn't loaded; pass `lut` or `lut_path`.")
    }

    // The crop, in the source's pixels: the base's, or crop_image's change to it, kept inside the
    // source (a record is read from a file; an agent's numbers are checked by `CropArguments`).
    // heal_image's strokes, likewise in the source's pixels, checked by `HealArguments`.
    var healOffsets: [[Double]] = []
    if crop != nil || cropChange != nil || healChange != nil {
      guard let tensorId = source.imageTensorId, let picture = await project.read({ $0.image(tensorId: tensorId) }) else {
        throw ToolError("Step \(source.id.logicalTime)'s image couldn't be read.")
      }
      let width = picture.width, height = picture.height
      if let healChange {
        let made = try healChange.strokes(over: heal, width: width, height: height)
        heal = made.strokes
        healOffsets = made.offsets
      }
      if let cropChange { crop = try cropChange.crop(over: crop, width: width, height: height) }
      crop = EditRetouch.effectiveCrop(crop, imageWidth: width, imageHeight: height).map { applied in
        // The ratio it's held to stays with it, for the screen's lock.
        var kept = applied
        kept.aspect = crop?.aspect
        kept.swapped = crop?.swapped ?? false
        return kept
      }
    }

    // Written before the job runs, so the look is kept even if the render fails.
    let saved = try saving.map { destination in
      try Self.saveProfile(to: destination, library: grainProfiles, replaces: arguments["replace_profile"] as? Bool == true) { name in
        GrainProfile.saving(
          name: name ?? profileName ?? "Profile", source: profileSource, created: GrainProfile.day(Date()), options: look,
          context: context, referenceName: referenceName)
      }
    } ?? [:]

    let edit = Edit.Job(
      project: project.name, sourceTensorId: source.tensorId, options: options, profileName: profileName,
      referenceTensorId: referenceTensorId, referenceName: referenceName, context: context, retouch: Edit.Retouch(crop: crop, heal: heal))
    // Another call's job for the same edit: this call answers with it.
    if let existing = jobs.values.first(where: { $0.finishedAt == nil && $0.edit?.isSameEdit(as: edit) == true }) {
      return try Self.adding(saved, to: try await answer(existing, background: background, progress: progress))
    }
    let sourceStep = source.id.logicalTime
    let editedStep = given.id.logicalTime
    let label = healChange != nil ? (heal.isEmpty ? "Clear heal of step \(sourceStep)" : "Heal step \(sourceStep)")
      : cropChange == nil ? "Edit look of step \(sourceStep)" : (crop == nil ? "Uncrop step \(sourceStep)" : "Crop step \(sourceStep)")
    let started = try await startJob(tool: tool, label: label, edit: edit, background: background, progress: progress) { [weak self] update in
      guard let self else { throw CancellationError() }
      update(Progress(step: 0, total: nil, message: "Waiting for the current run to finish", isQueued: true))
      // Named as it's called now: a rename while the job waited moved it.
      let (step, savedIn, drawing) = try await self.create.edit(forAgent: edit, item: source) { done, message in
        update(Progress(step: done, total: 1_000, message: message))
      }
      // A sketch's edit is saved after its drawing (`CreateModel.sketchDrawing`): that's the source.
      var result: [String: Any] = [
        "project": savedIn, "history_step": step.id.logicalTime, "step_id": step.tensorId,
        "source_step": drawing?.id.logicalTime ?? sourceStep, "source_step_id": (drawing ?? source).tensorId,
        "options": Self.lookJSON(step.sidecar.edit?.options ?? options), "width": step.sidecar.width, "height": step.sidecar.height,
      ]
      if given.tensorId != source.tensorId {
        result["edited_step"] = editedStep
        result["edited_step_id"] = given.tensorId
      }
      if let drawing {
        result["drawing_step"] = drawing.id.logicalTime
        result["drawing_step_id"] = drawing.tensorId
        result["sketch_step"] = sourceStep
        result["sketch_step_id"] = source.tensorId
      }
      // The crop in the source's pixels, or null for none: coordinates are always the source's.
      result["crop"] = (step.sidecar.edit?.crop ?? crop).map { Self.cropJSON($0) as Any } ?? NSNull()
      // The strokes the step has, in the source's pixels (each its own offset).
      result["heal_spots"] = step.sidecar.edit?.heal?.count ?? heal.strokes.count
      if healChange != nil {
        result["spots"] = heal.strokes.count
        result["offsets"] = healOffsets
      }
      if let profileName { result["profile"] = profileName }
      if let referenceName { result["reference"] = referenceName }
      if let lut = options.lut.name { result["lut"] = lut }
      if let report { result["match_report"] = report }
      result.merge(saved) { $1 }
      var allNotes = notes
      if savedIn != self.create.history.project.name {
        allNotes.append("Saved into “\(savedIn)”, the project the step is in; another project is open now.")
      }
      if !allNotes.isEmpty { result["notes"] = allNotes }
      self.lastResult = healChange != nil ? "\(heal.isEmpty ? "Cleared the heal of" : "Healed") step \(sourceStep) in \(savedIn)"
        : cropChange == nil
        ? "Edited the look of step \(sourceStep) in \(savedIn)" : "\(crop == nil ? "Uncropped" : "Cropped") step \(sourceStep) in \(savedIn)"
      var answer = try Self.textResult(json: result)
      answer["structuredContent"] = Self.tidy(result)
      return answer
    }
    // A background call's first answer says it too.
    return try Self.adding(saved, to: started)
  }

  /// Whether `edit_image_look`'s `options` ask for a match to the target themselves: an amount
  /// above 0. Naming the target, or turning a match off, asks for none.
  nonisolated static func asksToMatch(_ options: Any?) -> Bool {
    let sections = options as? [String: Any]
    func amount(_ section: String, _ key: String) -> Double {
      ((sections?[section] as? [String: Any])?[key] as? NSNumber)?.doubleValue ?? 0
    }
    return amount("histogram", "amount") > 0 || ["tint", "saturation", "brightness", "contrast"].contains { amount("match", $0) > 0 }
  }

  /// Where a call's look is also saved as a profile.
  enum ProfileDestination {
    /// `save_profile`: the library, under this name.
    case library(name: String)
    /// `save_profile_to`: a file, or a folder the file goes in under the profile's name.
    case file(URL)
    case folder(URL)
  }

  /// `save_profile` or `save_profile_to`, checked before the call does any work. Whether it may
  /// replace what's there is `saveProfile`'s, which has the profile to compare with it.
  static func profileDestination(_ arguments: [String: Any]) throws -> ProfileDestination? {
    if let given = arguments["replace_profile"], !isBoolean(given) { throw ToolError("`replace_profile` must be true or false.") }
    if arguments["save_profile"] != nil, arguments["save_profile_to"] != nil {
      throw ToolError("Pass `save_profile` (a name in the library) or `save_profile_to` (a file), not both.")
    }
    if let given = arguments["save_profile"] { return .library(name: try profileName(given)) }
    if let path = arguments["save_profile_to"] {
      guard let path = path as? String, !path.isEmpty else { throw ToolError("`save_profile_to` is a file or folder path.") }
      // The one path everything after this goes by, so what's checked is what's written: "a/../b"
      // is "b" whether or not there's an "a", and a link is the file it leads to.
      let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardized.resolvingSymlinksInPath()
      var isDirectory: ObjCBool = false
      if path.hasSuffix("/") || (FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue) {
        return .folder(url)
      }
      return .file(url.lastPathComponent.contains(".") ? url : url.appendingPathExtension(GrainProfile.fileExtension))
    }
    return nil
  }

  /// A library name an agent gave, trimmed. Not one whose file would be hidden, which the library
  /// skips, or longer than a file name can be.
  nonisolated static func profileName(_ given: Any) throws -> String {
    guard let name = (given as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
      throw ToolError("`save_profile` is a name for the profile.")
    }
    guard !name.hasPrefix("."), name.utf8.count <= 200, !name.contains(where: \.isNewline) else {
      throw ToolError("`save_profile` can't start with a period, have more than one line or be longer than 200 bytes.")
    }
    return name
  }

  /// Writes the profile `make` gives (for a name, or nil for its own) to `destination`: the answer's
  /// `saved_profile_name` for one in the library, and its path. One written into the library's
  /// folder is listed at once, so the Edit screen's menu has it.
  ///
  /// In the library, a profile that has the name, or a file already there, is replaced only with
  /// `replaces`. The very profile that's there already is an answer, not an error, so a call sent
  /// again gives what it gave before. A file outside the library is written over, as any `save_to`
  /// is.
  static func saveProfile(
    to destination: ProfileDestination, library: GrainProfileStore, replaces: Bool, make: (String?) -> GrainProfile
  ) throws -> [String: Any] {
    var url = library.directory
    do {
      let profile: GrainProfile
      switch destination {
      case .library(let name):
        profile = make(name)
        library.reload()
        url = library.url(for: name)
      case .file(let file):
        profile = make(GrainProfile.baseName(of: file))
        url = file
      case .folder(let folder):
        profile = make(nil)
        url = folder.appending(path: LayoutStore.fileName(profile.name) + "." + GrainProfile.fileExtension)
      }
      let inLibrary = library.holds(url)
      if inLibrary {
        if case .library = destination {} else { library.reload() }
        if let listed = library.name(at: url), let stored = library.profile(named: listed), isSame(stored, profile) {
          return ["saved_profile_name": listed, "saved_profile": url.path]
        }
        let taken = library.profile(named: profile.name) != nil
        if taken, !replaces {
          throw ToolError("There's already a profile named “\(profile.name)” in the library. Pass replace_profile: true to replace it, or choose another name.")
        }
        if taken, library.name(at: url) != profile.name {
          throw ToolError("The library's “\(profile.name)” is in \(library.url(for: profile.name).lastPathComponent), so writing \(url.lastPathComponent) would make a second one. Use save_profile to replace it, or choose another file name.")
        }
        if !replaces, FileManager.default.fileExists(atPath: url.path) {
          throw ToolError("There's already a \(url.lastPathComponent) in the profile library. Pass replace_profile: true to replace it, or choose another name.")
        }
      }
      if case .library(let name) = destination {
        url = try library.save(profile)
        return ["saved_profile_name": name, "saved_profile": url.path]
      }
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try profile.write(to: url)
      if inLibrary { library.reload() }
    } catch let error as ToolError {
      throw error
    } catch {
      throw ToolError("Couldn't save the profile to \(ToolContext.current.isRemote ? "the library" : url.path): \(error.localizedDescription)")
    }
    var saved: [String: Any] = ["saved_profile": url.path]
    if library.holds(url), let name = library.name(at: url) { saved["saved_profile_name"] = name }
    return saved
  }

  /// Whether two profiles are the same but for the day they were made.
  private static func isSame(_ stored: GrainProfile, _ profile: GrainProfile) -> Bool {
    var stored = stored
    stored.created = profile.created
    return stored == profile
  }

  /// `answer`, a tool's JSON result, with `fields` in it too. A task's answer, which has no
  /// content yet, is left alone.
  private static func adding(_ fields: [String: Any], to answer: [String: Any]) throws -> [String: Any] {
    guard !fields.isEmpty, let content = answer["content"] as? [[String: Any]], let text = content.first?["text"] as? String,
          var object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    else { return answer }
    let isRemote = ToolContext.current.isRemote
    let fields = fields.filter { !isRemote || !AgentPathGuard.pathResultKeys.contains($0.key) }
    object.merge(fields) { $1 }
    var answer = answer
    answer["content"] = try textResult(json: object)["content"]
    if var structured = answer["structuredContent"] as? [String: Any] {
      structured.merge(fields) { $1 }
      answer["structuredContent"] = structured
    }
    return answer
  }

  static func shortened(_ prompt: String) -> String {
    let line = prompt.split(whereSeparator: \.isNewline).joined(separator: " ")
    return line.count > 160 ? String(line.prefix(160)) + "…" : line
  }

  /// The main window's undo manager, which the Create screen's ⌘Z uses.
  static var mainWindowUndoManager: UndoManager? {
    undoManagerForChecks
      ?? NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true && $0.isVisible }?.undoManager
  }

  /// The undo manager a scripted check chose for its whole run (the window's, or a stand-in when
  /// a launch with the screen locked opens no window). Never set in normal use.
  static var undoManagerForChecks: UndoManager?

  /// Whether two configurations hold the same value for every setting.
  private static func sameSettings(_ a: PipelineConfiguration?, _ b: PipelineConfiguration?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    return a.model == b.model && SettingsRegistry.all.allSatisfy { $0.get(a) == $0.get(b) }
  }

  /// Waits a moment for an undo group still open on the main window's undo manager (a user's
  /// event's, which the undo manager closes itself: closing it here would make that close throw),
  /// so the change after it can be a ⌘Z step of its own. Called before a tool reads the state it
  /// changes, so an edit the user makes meanwhile isn't overwritten. Gives up when the call is
  /// cancelled.
  static func settleUndo() async {
    guard let undoManager = mainWindowUndoManager else { return }
    let deadline = Date().addingTimeInterval(0.3)
    while undoManager.groupingLevel > 0, Date() < deadline {
      guard (try? await Task.sleep(for: .milliseconds(5))) != nil else { break }
    }
  }

  /// Makes `change` (which registers undo) a ⌘Z step of its own on the main window's undo
  /// manager; call `settleUndo` first. It groups by event, and agent calls reach the main actor
  /// through dispatch, not as events: with no user event between calls, AppKit never closes the
  /// event group a change opens (`beginUndoGrouping` at level 0 opens one too), so every call
  /// until the next event would be one step. So at level 0 the change gets a plain group, with
  /// grouping by event off just while it's open, and leaves nothing open. In the rare case a
  /// user's group is still open after `settleUndo`, the change joins it, keeping its name.
  @discardableResult
  static func asOneUndoStep<T>(_ change: (UndoManager?) throws -> T) rethrows -> T {
    guard let undoManager = mainWindowUndoManager else { return try change(nil) }
    guard undoManager.groupingLevel == 0 else {
      let name = undoManager.undoActionName
      defer { undoManager.setActionName(name) }
      return try change(undoManager)
    }
    let groupsByEvent = undoManager.groupsByEvent
    undoManager.groupsByEvent = false
    undoManager.beginUndoGrouping()
    defer {
      undoManager.endUndoGrouping()
      undoManager.groupsByEvent = groupsByEvent
    }
    return try change(undoManager)
  }

  // MARK: - Helpers

  /// The model's recommended settings with its default preset, as Create starts from.
  func defaults(for model: String) async throws -> PipelineConfiguration {
    let template = try await create.backend(for: .local).loadPipeline(for: model)
    var configuration = ModelDefaults.recommended(for: model, configuration: template)
    for (id, value) in presets.defaultPreset(for: model)?.values ?? [:] {
      SettingsRegistry.byID[id]?.set(&configuration, value)
    }
    return configuration
  }

  func apply(presetNamed name: String, model: String, to configuration: inout PipelineConfiguration) throws {
    let usable = presets.presets(for: model)
    guard
      let preset = (usable.own + usable.shared).first(where: {
        $0.name.caseInsensitiveCompare(name) == .orderedSame
      })
    else {
      throw ToolError("No preset “\(name)” for \(model). See list_presets.")
    }
    for (id, value) in preset.values {
      SettingsRegistry.byID[id]?.set(&configuration, value)
    }
  }

  /// A downloaded model by file or name; nil means the app's selected model.
  func resolveModel(_ name: String?) throws -> String {
    guard let name, !name.isEmpty else {
      guard let selected = create.selectedModel else { throw ToolError("No model is downloaded.") }
      return try resolveModel(selected)
    }
    if let model = create.models.first(where: { $0.file == name })
      ?? create.models.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })
    {
      // A refiner-only file runs as part of its model, as Create selects it.
      return ModelDefaults.hiddenModelParents[model.file] ?? model.file
    }
    throw ToolError("“\(name)” isn't a downloaded model. See list_models.")
  }

  /// The LoRAs a run on Create's Run on target can use, as its pickers offer them.
  private var loraCatalog: [ModelLibrary.LoRA] {
    create.library.map(create.availableLoRAs(in:)) ?? []
  }

  /// What an agent is told when a run of `model` with `refiner` leaves out some of `loras` for being
  /// trained for the other Ideogram 4 version (`LoRAVersions.skipped`, which the engine applies),
  /// with their names from `catalog`; nil when it leaves out none. `ran`: the run was made, rather
  /// than set up on the Create screen.
  nonisolated static func skippedLoRANote(
    loras: [String], model: String, refiner: String?, catalog: [ModelLibrary.LoRA], ran: Bool
  ) -> String? {
    let modelVersion = LoRAVersions.ideogramVersion(ofModel: model)
    let skipped = LoRAVersions.skipped(
      loras: loras, trainedFor: { file in catalog.first { $0.file == file }?.trainedFor }, model: modelVersion,
      refiner: refiner.flatMap(LoRAVersions.ideogramVersion(ofModel:)))
    guard !skipped.isEmpty else { return nil }
    let names = skipped.map { file in
      catalog.first { $0.file == file }.map { "“\($0.name)” (\($0.file), trained for \($0.family))" } ?? file
    }
    let model = modelVersion.map(LoRAVersions.familyName(trainedFor:)).map { "\(model) (\($0))" } ?? model
    let list = names.joined(separator: ", ")
    return ran
      ? "Ran without \(list): it doesn't fit \(model), so the run left it out. See list_loras with model."
      : "\(list) doesn't fit \(model), so runs leave it out. See list_loras with model."
  }

  /// Mirrors `CreateModel.usesReferences`. ModelZoo only knows a community model's version once
  /// its pipeline has loaded, so the catalog's version name is checked too.
  func takesReferences(model: String, loras: [String]) -> Bool {
    if ModelZoo.versionForModel(model) == .qwenImage2_1
      || create.models.first(where: { $0.file == model })?.version == "Qwen Image 2.1"
    {
      return true
    }
    let modifiers = [ModelZoo.modifierForModel(model)] + loras.map(LoRAZoo.modifierForModel)
    return modifiers.contains {
      switch $0 {
      case .kontext, .kontextKv, .qwenimageEditPlus, .qwenimageEdit2511, .fl2va, .ref2va: true
      default: false
      }
    }
  }

  nonisolated static func loadImage(_ source: String) throws -> CGImage {
    if source.hasPrefix("data:") {
      guard let comma = source.firstIndex(of: ","),
        let data = Data(base64Encoded: String(source[source.index(after: comma)...])),
        let image = ImageLoader.image(from: data)
      else { throw ToolError("Couldn't decode the data: URL image.") }
      return image
    }
    guard AgentPathGuard.allowsImageSource(source, isRemote: ToolContext.current.isRemote) else {
      throw ToolError(AgentPathGuard.pathMessage)
    }
    let url = URL(fileURLWithPath: (source as NSString).expandingTildeInPath)
    guard let image = ImageLoader.image(at: url) else {
      throw ToolError("Couldn't read an image at \(url.path).")
    }
    return image
  }

  /// The image `loadImage` reads from `source` as a moodboard item, its full-size copy made from the
  /// file's data (`FullPicture`).
  nonisolated static func loadMoodboardItem(_ source: String, weight: Float) throws -> MoodboardItem {
    guard let data = imageData(source), let image = ImageLoader.image(from: data) else {
      return Moodboard.item(try loadImage(source), weight: weight)
    }
    return Moodboard.item(image, weight: weight, full: FullPicture(image, source: data))
  }

  /// The data of the image file `source` names or holds; nil when it can't be read, or the call may
  /// not read it, which `loadImage` gives the reason for.
  private nonisolated static func imageData(_ source: String) -> Data? {
    if source.hasPrefix("data:") {
      return source.firstIndex(of: ",").flatMap { Data(base64Encoded: String(source[source.index(after: $0)...])) }
    }
    guard AgentPathGuard.allowsImageSource(source, isRemote: ToolContext.current.isRemote) else { return nil }
    return try? Data(contentsOf: URL(fileURLWithPath: (source as NSString).expandingTildeInPath))
  }

  private static func outputURL(_ saveTo: String?, name: String, extension ext: String) throws -> URL {
    let fileManager = FileManager.default
    var folder = TemporaryFiles.folder(.agent)
    if let saveTo, !saveTo.isEmpty {
      // `call` refuses it first; this keeps any other way in shut too.
      guard !ToolContext.current.isRemote else { throw ToolError(AgentPathGuard.saveToMessage) }
      let url = URL(fileURLWithPath: (saveTo as NSString).expandingTildeInPath)
      var isDirectory: ObjCBool = false
      let exists = fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
      if !(exists && isDirectory.boolValue), !saveTo.hasSuffix("/") {
        try fileManager.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return url.pathExtension.isEmpty ? url.appendingPathExtension(ext) : url
      }
      folder = url
    }
    try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder.appending(path: name).appendingPathExtension(ext)
  }

  nonisolated static func describe(_ state: MediaGenerationPipeline.State) -> String {
    switch state {
    case .downloading(let received, let total):
      return total > 0 ? "Downloading \(received * 100 / total)%" : "Downloading"
    case .encodingText: return "Encoding prompt"
    case .encodingInputs: return "Encoding inputs"
    case .generating(let step, let total): return "Step \(step) of \(total)"
    case .decoding: return "Decoding"
    case .postprocessing, .completed: return "Finishing"
    case .cancelling, .cancelled: return "Cancelling"
    default: return "Preparing"
    }
  }

  /// The inline copy: JPEG keeps the response small; the full PNG is on disk.
  static func jpeg(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
    else { return nil }
    CGImageDestinationAddImage(
      destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
  }

  /// Settings are Floats; printed as Doubles they read 0.69999999999999996.
  static func tidy(_ value: Any) -> Any {
    switch value {
    case let dictionary as [String: Any]: return dictionary.mapValues(tidy)
    case let array as [Any]: return array.map(tidy)
    case let number as NSNumber where CFNumberIsFloatType(number):
      return Double(String(format: "%.6g", number.doubleValue)) ?? number
    default: return value
    }
  }

  nonisolated static func roundTo64(_ value: Int) -> Int {
    max(Int((Double(value) / 64).rounded()), 1) * 64
  }

  nonisolated static func int(_ value: Any?) -> Int? {
    (value as? NSNumber).map(\.intValue) ?? (value as? String).flatMap { Int($0) }
  }

  /// Whether a JSON value is true or false rather than a number: both arrive as `NSNumber`, and
  /// `as? Bool` / `as? NSNumber` take either.
  nonisolated static func isBoolean(_ value: Any) -> Bool {
    (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
  }

  nonisolated static func double(_ value: Any?) -> Double? {
    (value as? NSNumber).map(\.doubleValue) ?? (value as? String).flatMap { Double($0) }
  }

  static func jsonObject(_ data: Data?) -> Any {
    data.flatMap { try? JSONSerialization.jsonObject(with: $0) } ?? NSNull()
  }

  static func textResult(json: Any) throws -> [String: Any] {
    let data = try JSONSerialization.data(
      withJSONObject: tidy(json), options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    return ["content": [["type": "text", "text": String(decoding: data, as: UTF8.self)]]]
  }

  static func textResult(_ text: String) -> [String: Any] {
    ["content": [["type": "text", "text": text]]]
  }
}
#endif
