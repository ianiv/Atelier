# Roadmap

Planned work that isn't built yet. Items marked **User request** or **User-reported bug** came from Atelier users.

## Models and LoRAs

- **pi-H3 (2- and 4-step MiniMax H3 video).** **User request.** [Lakonik/pi-H3](https://huggingface.co/Lakonik/pi-H3) ([docs](https://github.com/Lakonik/LakonLab/blob/main/docs/piH3.md), MiniMax H3 Community License) distills H3 video+audio to 2 or 4 steps. Its four adapters (2/4 step, each with or without DWD) are LoRAs on attention out and feed-forward plus full replacements for every block's `adaln_proj` (`[96768, 8]`), `norm_out`, `proj_out` and `audio_proj_out`, trained on the pruned H3 (`multimodalart/MiniMax-H3-Pruned`: `adaln_rank` 8, 1025-entry time table), so they ship as a merged checkpoint (pruned base + adapter, then Make 8-bit Copy), not a LoRA. Check that the engine's curve-form time path (`layout.usesTimeCurve`) loads that layout. Sampling is one Euler step per network call, no guidance, on fixed grids (`max_raw_t` 0.93 / 0.96, `final_step_size_scale` 0.6, shift 12 video / 3 audio): 2-step video σ [0.99374, 0.86534], audio [0.97552, 0.61636]; 4-step video [0.99654, 0.96445, 0.89930, 0.69565], audio from the same formula with shift 3 (`RFSigmaGridDiscretization`, separate audio grid). Stage 1: the non-DWD adapters, decoded by the H3 VAE, plus defaults (guidance 1, 24 fps, 17n+5 frames, 768 short side) and `docs/video.md`. Stage 2: DWD, which decodes pixels from the last step's features (`dwd_norm_out` → `SolH3DWDHead`: 8 blocks × 2048, 4 register tokens, 4×32×32 pixel patches, its own path for every 5th frame) instead of the video VAE; needs an engine port of the head (read LakonLab's `DWDHeadMixin` first) and a sampler that returns features. Audio still decodes through the audio VAE.

## Video references

- **Up to three reference videos (H3 Ref2VA).** **User request.** The model takes up to 3 clips as `<Video 1>`–`<Video 3>` (2–15 s each, ≤ 15 s in total, ≤ 12 reference files overall); today only the canvas clip goes in, as `<Video 1>`. Needs an engine change: the port reads a reference clip only from the canvas tensor, so moodboard clips would go in as further videos, each with its own length, 24 fps resampling, 17n+5 snap and `resolve_canvas_size` canvas, placed on the clock before the target like the first. Then: video entries on the moodboard (imported media and History clips), labels, the refusal rules per clip, SavedQueue / remote / agent plumbing, docs.
- **Video plus audio references.** **User request.** Atelier refuses a reference clip together with an audio input, copying the engine CLI. MiniMax's pipeline accepts both: the clip's own soundtrack (or another file) goes in as `<Audio N>`, which an edit that keeps the original sound needs. Check what the engine port does with a canvas clip and an audio tensor together, lift the refusal once it works, and offer the clip's own soundtrack as the audio reference. Related exactness gaps from the same comparison: frames go to the text encoder as images, not video tokens, and are resized bilinear, not Lanczos.

## Inspector

- **Paste Settings changes only what the JSON names.** **User request.** Users paste partial Draw Things configurations, such as LoRA-only JSON to swap character or style LoRAs, and expect every other setting to stay as it is, which is what Draw Things does. Atelier's `CreateModel.paste` applies the pasted dump on top of `recommended` (the model's defaults plus its default preset), so every setting the JSON leaves out goes back to the default. Paste should change only the settings in the clipboard, whatever they are, and leave every other setting as it is, including when the pasted model switches models (`pendingSettings`). Load Settings from Image is different: it keeps loading every setting the image carries, so it must stop sharing Paste's path where they'd diverge (its doc comment says it works like Paste Settings). Presets stay as they are.

## Canvas

- **Select by description.** Type what you want selected ("the red car", "her hair") and Segment Anything selects it. The Select tool had a placeholder **Select:** text field for this, removed in 6423498 because the feature was never finished.

## Edit screen

- **Frequency separation.** Split the image on the Edit screen into a low-frequency band (blurred copy: colour, tone, soft shading) and a high-frequency band (original minus the blur: texture, pores, fine detail), which add back up exactly. Edit one band without touching the other: smooth blotchy colour on the low band without smudging texture, heal marks on the high band without shifting the colour under them. The Heal tool (and any other Edit screen brush) gets a band choice (Texture / Color / Both) plus a blur radius for the split. Uses no model; recorded in the edit's look (`Edit.Record`) like the rest. Builds on Tool UI and Blemish removal.
- **Experimental: frequency separation with edit models.** After the items above. A merge option per Edit run that recombines the result with the original by band (the split from Frequency separation), as a step after an ordinary run. Only for edits that stay aligned pixel for pixel (relight, recolor, refine); edits that move or reshape things ghost, so it's never the default, and the blur radius must exceed the detail being kept.
  - **Keep original texture:** the model's low band (light, colour, mood) under the original's high band, so pores, grain, hair and sharpness survive the VAE round trip, with less identity drift.
  - **Keep original color:** the original's low band under the model's high band, for refine / add-detail passes: new detail without colour or exposure drift (what Match Colors… corrects today, more exactly).

## Projects

- **Configurable projects folder.** Projects always live in `~/Pictures/Atelier/Projects/`. Let Settings choose the folder, like the models folder. Decide what happens to the projects already there (move them, or leave them and just switch), and handle a folder that goes missing (an unmounted external drive). The current project, session state and queued jobs, which name projects, must follow the change. On iPad the folder needs a security-scoped bookmark.

## Agents (MCP)

- **Agents can switch the open project.** Agents work in the open project and can't change it: `list_history`, `history_step` and the Create screen tools all mean the current project, and only `get_image` (with `job_id`) looks in others. Add tools to list projects and to open one (`HistoryStore.open`), as choosing a project in the app does. Decide what happens to queued and running jobs (they stay pinned to the project they were queued in) and to the Create screen's canvas and moodboard, and whether an agent can also create a project.
- **Agents can rate images.** `list_history` reports each step's star rating, but nothing sets it. Add a tool (or an argument on an existing one) taking `history_step`, or several, and 0–5 stars, through `HistoryStore.setRating` like the History screen's Rating menu. Steps by `history_step` can be ambiguous, so take `history_step_id` too.

## Performance and quality

- **Four more MPS ops still average over several axes.** **Found during bug fixing.** `reduce_mean_mps.m` (line 53), `mse_mps.m` (49), `rmsnorm_gated_mps.m` (124) and `rmsnorm_cmul_mps.m` (63) in libccv still use the multi-axis `meanOfTensor`, which can give different results run to run, as the softmax and layer-norm ops did. Switch them to `ccv_nnc_mps_graph_ordered_mean`.
- **FP16 PV for Metal Quantized Attention.** **User request.** With quantized attention on, the PV product (attention weights × values) runs in int8, which users see as a clear loss of fine detail on many models: an 8-bit SH (`-S`) model on an M5 comes out softer than the same run on DT+ or an NVIDIA gRPC server. Add a middle choice between Prefer Quantized Attention and Prefer Non-Quantized Attention that keeps QK quantized and does PV in FP16 (reported ~15% slower). Investigate: where the engine picks the quantized attention kernel and whether it already has an FP16-PV variant (ccv/s4nnc fork), how the setting reaches it (MGK `Configuration` or an engine-only `PipelineConfiguration` setting), which models/chips use it, and a same-seed comparison (int8 PV, FP16 PV, non-quantized) with timings on an M5.

## Known failures


- **Clip playback falls behind.** `--canvas-clip-check` "the picture keeps up" showed 4 of 48 frames in 2 s on a copy of the HyperFlow project, with and without the 2026-11-21 fixes. The screen was locked during those runs, which may be the cause; rerun unlocked before investigating. Cause found 2026-12-15: during a generation, playback decodes frames the playhead has already passed; a fix is being built.

## Tests and checks

- **Check SD 2.x and SDXL after the MPS softmax change.** **Found during bug fixing.** No SD 2.x or SDXL model is on the dev Mac, so neither has been run since the change. Generate with each and compare against a run from before it.
- **Scripted runs still write `@AppStorage` keys to the user's saved settings.** For example `inspectorShown` (`AtelierApp.swift`) and the Upscale sheet's method and scale. Move them to the run's volatile defaults (`RunDefaults`), as the canvas and Add To settings are.

## Upstream

- **Report or patch libccv's BF16 → FP16 conversion.** `ccv_bfloat_to_half_precision` in `lib/ccv_util.c` (liuliu/ccv, at 710baf94 as pinned through s4nnc; added in 819aa2af, 2025-01) builds its union from `f[i]`, the output buffer, instead of `h[i]`, the input: `u = { .h = { 0, f[i] } };` should be `u = { .h = { 0, h[i] } };`. Every CPU `Tensor<Float16>(from:)` of a BFloat16 tensor returns garbage. In Draw Things it shows when Merge LoRA is Always on a BF16 model (e.g. `moodypromix_zitv13_f16`, whose linear weights are BF16): merged images are grey noise. Atelier works around it in the engine fork by converting through Float32 (branch `bf16-lora-merge`, 2026-11-22). The sibling `ccv_bfloat_to_double` has the same kind of typo (`h[1]` for `h[i]`, line 1827), already reported as https://github.com/liuliu/ccv/issues/270 (open, no replies), with a fix in https://github.com/liuliu/ccv/pull/281 (open since 2026-10-13, unreviewed). That PR fixes only `ccv_bfloat_to_double`, not `ccv_bfloat_to_half_precision`: comment on it asking to include the one-line half-precision fix too, or open a separate PR. Once upstream ccv is fixed and the s4nnc/engine pins pick it up, the workaround can go.
