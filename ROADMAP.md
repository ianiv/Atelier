# Roadmap

Planned work that isn't built yet. Items marked **User request** or **User-reported bug** came from Atelier users.

## Models and LoRAs

- **pi-H3 (2- and 4-step MiniMax H3 video).** **User request.** [Lakonik/pi-H3](https://huggingface.co/Lakonik/pi-H3) ([docs](https://github.com/Lakonik/LakonLab/blob/main/docs/piH3.md), MiniMax H3 Community License) distills H3 video+audio to 2 or 4 steps. Its four adapters (2/4 step, each with or without DWD) are LoRAs on attention out and feed-forward plus full replacements for every block's `adaln_proj` (`[96768, 8]`), `norm_out`, `proj_out` and `audio_proj_out`, trained on the pruned H3 (`multimodalart/MiniMax-H3-Pruned`: `adaln_rank` 8, 1025-entry time table), so they ship as a merged checkpoint (pruned base + adapter, then Make 8-bit Copy), not a LoRA. Check that the engine's curve-form time path (`layout.usesTimeCurve`) loads that layout. Sampling is one Euler step per network call, no guidance, on fixed grids (`max_raw_t` 0.93 / 0.96, `final_step_size_scale` 0.6, shift 12 video / 3 audio): 2-step video σ [0.99374, 0.86534], audio [0.97552, 0.61636]; 4-step video [0.99654, 0.96445, 0.89930, 0.69565], audio from the same formula with shift 3 (`RFSigmaGridDiscretization`, separate audio grid). Stage 1: the non-DWD adapters, decoded by the H3 VAE, plus defaults (guidance 1, 24 fps, 17n+5 frames, 768 short side) and `docs/video.md`. Stage 2: DWD, which decodes pixels from the last step's features (`dwd_norm_out` → `SolH3DWDHead`: 8 blocks × 2048, 4 register tokens, 4×32×32 pixel patches, its own path for every 5th frame) instead of the video VAE; needs an engine port of the head (read LakonLab's `DWDHeadMixin` first) and a sampler that returns features. Audio still decodes through the audio VAE.

## Video references

- **Exact reference clips for H3 Ref2VA.** Reference clips still differ from MiniMax's pipeline in two ways: their frames go to the text encoder as images, not video tokens, and they're resized bilinear, not Lanczos.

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
- **Media upload for agents.** Agents send images as `data:` URLs or file paths, and agents on other devices can't use paths at all (MCP.md, "From another device"). So a remote agent pays about 33% base64 overhead inside a JSON body capped at 64 MB (`LoopbackHTTPServer.maxBodySize`), and can't send audio, a video (`import_video`), a `.cube` LUT, a grain reference or a mask file at all. Draw Things' MCP server (v1.0) has a binary `POST /media` beside `/mcp` that answers with an id, which its tools take as `media_id`, `mask_id`, `audio_id` and `reference_image_ids`. Add the same: `POST /media` with the raw bytes and a `Content-Type`, behind the same access rules as `/mcp` (loopback, or the token from other devices, the same Origin check and TLS), returning an opaque id plus kind, size and, for audio and video, length. Every argument that takes a path or `data:` URL also takes `media:<id>`, and `import_video`, `audio`, `lut_path` and `reference_path` take it from other devices too. Decide where uploads live (a temporary folder, removed after an hour unused or when Atelier quits, like jobs), a per-file and total size limit, and whether a body over 64 MB streams to disk instead of being held in memory. Document it in MCP.md, and add an automation check (`--agent-net-check` for the remote path).

## Performance and quality

- **Four more MPS ops still average over several axes.** **Found during bug fixing.** `reduce_mean_mps.m` (line 53), `mse_mps.m` (49), `rmsnorm_gated_mps.m` (124) and `rmsnorm_cmul_mps.m` (63) in libccv still use the multi-axis `meanOfTensor`, which can give different results run to run, as the softmax and layer-norm ops did. Switch them to `ccv_nnc_mps_graph_ordered_mean`.
- **FP16 PV for Metal Quantized Attention.** **User request.** With quantized attention on, the PV product (attention weights × values) runs in int8, which users see as a clear loss of fine detail on many models: an 8-bit SH (`-S`) model on an M5 comes out softer than the same run on DT+ or an NVIDIA gRPC server. Add a middle choice between Prefer Quantized Attention and Prefer Non-Quantized Attention that keeps QK quantized and does PV in FP16 (reported ~15% slower). Investigate: where the engine picks the quantized attention kernel and whether it already has an FP16-PV variant (ccv/s4nnc fork), how the setting reaches it (MGK `Configuration` or an engine-only `PipelineConfiguration` setting), which models/chips use it, and a same-seed comparison (int8 PV, FP16 PV, non-quantized) with timings on an M5.

- **Ship our own preview decoders.** Live previews (and any fast draft mode) decode with tiny autoencoders, which Atelier copies at build time from `/Applications/Draw Things.app` (`*_tae.zip`). `release.sh` leaves them out because DT's Core ML conversions aren't ours to redistribute, so released builds have no live previews. The weights underneath are madebyollin's MIT-licensed tiny autoencoders (their class names match DT's files): [taesd](https://github.com/madebyollin/taesd) `taesd_*`, `taesdxl_*`, `taesd3_*`, `taef1_*` (FLUX.1, Z-Image), `taef2_*` (FLUX.2, FLUX.3, MOSS), `taeqi2_1_*` (Qwen Image 2.1); [taehv](https://github.com/madebyollin/taehv) `taew2_1` (Wan 2.1, Qwen Image), `taeltx_2`, `taeltx2_3`, `taeh3` (MiniMax H3). Convert them ourselves with coremltools into the exact layout the engine loads (`ImageConverter+CoreML.swift`): a `<family>_tae.zip` in the app's resources holding one fixed-size ML program per output size (`768`–`2048.mlmodelc`, Wan `512`–`1280`) plus one shared `weight.bin` that the engine copies into each, with the inputs, outputs, layout (NHWC / stateful NTHWC chunked for video) and FP16 I/O DT's models use; read DT's `model.mil` and `metadata.json` for those. Check the files' output against DT's for the same latents. Keep the conversion script and the pinned upstream weight revisions in the repo, build the zips into release builds, drop the copy-from-Draw-Things build phase, and credit madebyollin in NOTICE and Settings ▸ About.

## Known failures

None known.

## Tests and checks

- **Check SD 2.x and SDXL after the MPS softmax change.** **Found during bug fixing.** No SD 2.x or SDXL model is on the dev Mac, so neither has been run since the change. Generate with each and compare against a run from before it.
- **Scripted runs still write `@AppStorage` keys to the user's saved settings.** For example `inspectorShown` (`AtelierApp.swift`) and the Upscale sheet's method and scale. Move them to the run's volatile defaults (`RunDefaults`), as the canvas and Add To settings are.
