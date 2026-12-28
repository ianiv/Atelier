# Atelier

https://github.com/user-attachments/assets/d063933f-9fdb-4bfd-97ab-bfc6a12920b0

Atelier is a native macOS app for generating images with local models, with an iPad version in development. It runs the same engine as Draw Things ([draw-things-community](https://github.com/drawthingsai/draw-things-community)) inside the app, so there is no server to start: live previews, progress and Cancel all work in-process.

What it does today:

- Text to image with sensible per-model defaults, and every advanced setting one search away.
- Layout prompts for FLUX.3, Ideogram 4, Ideogram 4.6 dev and MOSS Image: draw boxes on the canvas and say what goes in each.
- Image to image: edit an image on the canvas, outpaint by moving it in the frame, and give edit models reference images on a moodboard.
- Video with LTX-2, MiniMax H3, Wan and the other video models the engine runs: text or an image to video, first and last frames, references, and sound (LTX and H3 make a soundtrack; H3 and LongCat take an audio file). Clips play inline and save as MP4.
- A video editor to put clips together on a timeline: trim, split, crossfade, continue a new video from any frame, and export one MP4.
- Image upscaling with ESRGAN models, FlashVSR+, Apple Super Resolution, SeedVR2 or **Kandinsky ImageSR 2.0** (full or 8-bit, with a creativity setting and a 1× enhance).
- Video upscaling: **Fast** (Apple Super Resolution), **Quality** (FlashVSR+, Turbo or Base), **ReCaVSR**, **Kandinsky 6.0 VSR 2.0** (each full or 8-bit; Kandinsky also at 2.25×, 480p to 1080p), **SeedVR2** or **MiniMax H3** (any length, up to 4K), as a new video in History or straight to a file with Export Video….
- Styles: prompt templates you pick on the Create screen, with thumbnails, and libraries you can import, export and browse as a web page.
- Jobs on another device: pair your Macs and iPads, then send images, videos, upscales and exports to whichever one should do the work, over your local network or from anywhere with Atelier's built-in Tailscale. Every connection is encrypted, and results come back to the project you sent them from.
- Presets and inspector layouts.
- History kept in projects, in Draw Things' project file format, with one-click "Use Settings" and 1 to 5 star ratings.
- A model and LoRA library: download from the community catalog, import `.safetensors` checkpoints and LoRAs, and make 8-bit copies of MOSS models.
- An MCP server so agents such as Claude Code can generate images and videos with your models, and read and change the Create screen alongside you.

## Download

Get the latest signed and notarized Atelier from [Releases](https://github.com/ianiv/Atelier/releases/latest): download the zip, open it and drag Atelier to Applications. From 0.3 on, it updates itself. It needs a Mac with Apple silicon running macOS 26 or later. To build it yourself instead, see [Getting started](docs/getting-started.md), which also covers the iPad version (an iPad with M1 or later, iPadOS 27; built from main and installed from Xcode, no download yet).

## How it differs from Draw Things

Atelier uses Draw Things' engine and project format, so your models and projects work in both. What it adds:

- **An inspector you shape yourself.** Search every setting, see what you've changed from the model's defaults in the Changed group, hide or show any setting, and keep named layouts you can export and share.
- **A queue.** Press Generate while an image is running to queue the next one, make ×N at once, reorder, pause and retry. Upscaled video exports wait their turn there too. Waiting images are kept when you quit.
- **Agents can make images.** A built-in MCP server lets agents such as Claude Code generate with your models, and their requests join the same queue. They can also read and change the Create screen's prompt and settings live, so you and the agent iterate on the same screen.
- **Branches you can see.** History shows every branch as a graph, and the recent strip switches between everything by time and just the current lineage.
- **Click to reuse.** Clicking a recent image brings back its prompt, size and settings. History supports selecting several images at once.
- **Presets as files.** Presets are kept apart from layouts, remember their model, and export and import as JSON.
- **A native Mac app.** Built in SwiftUI with Liquid Glass, it works the way you'd expect a Mac app to: menus and keyboard shortcuts, drag and drop, copy and paste, multiple selection and a Settings window (⌘,).

## Documentation

Start with the [user guide](docs/README.md).

- [Getting started](docs/getting-started.md): requirements, building and installing, choosing your models folder, your first image.
- [Creating images](docs/creating-images.md): the prompt, size and seed, the inspector, presets, image to image, the moodboard and upscaling images.
- [Styles](docs/styles.md): prompt templates, thumbnails, and importing and exporting style libraries.
- [Making videos](docs/video.md): video models, length, first and last frames, audio, upscaling (and getting FlashVSR+, ReCaVSR, Kandinsky VSR and the H3 upscaler), and exporting videos.
- [Putting videos together](docs/video-editor.md): assembling clips on a timeline, trimming, splitting and crossfades, continuing from any frame, and exporting.
- [The queue](docs/queue.md): queuing, pausing and reordering images, and upscaled exports.
- [Running jobs on another device](docs/remote.md): pairing, Tailscale or any network, video and upscaling on a server.
- [History and projects](docs/history.md)
- [Models and LoRAs](docs/models-and-loras.md): downloading, importing, Make 8-bit Copy, merging LoRAs into a model.
- [Settings](docs/settings.md): models folder, output folder and performance.
- [Atelier for agents (MCP)](MCP.md)
- [Certificates for HTTPS](docs/certificates.md): serving agents on other devices safely, with a Tailscale certificate or one you make.

## License

Atelier is free software, licensed under the [GNU General Public License v3.0](LICENSE). It is built on [draw-things-community](https://github.com/drawthingsai/draw-things-community), which is also GPL-3.0, and any app built on that engine must be GPL-3.0 as a whole. Models you use with Atelier keep their own licenses.

Video upscaling builds on [vpipe](https://github.com/tgo-app-dev/vpipe) (T-Go LLC), [FlashVSR/FlashVSR+](https://github.com/OpenImagingLab/FlashVSR) (OpenImagingLab) and [ReCaVSR](https://github.com/kopperx/ReCaVSR) (USTC), all Apache-2.0, and on [Kandinsky 6.0 VSR 2.0](https://github.com/kandinskylab/kandinsky-video-sr) (Kandinsky Lab, MIT) and the [MiniMax H3 latent upscaler](https://huggingface.co/LBH-123-AI/Minimax_h3_latent_Upscaler) (LBH-123-AI, Apache-2.0). Image upscaling with [Kandinsky ImageSR 2.0](https://github.com/kandinskylab/kandinsky-image-sr) (Kandinsky Lab, MIT; its 8-bit download is Kandinsky Lab's [INT8 ConvRot](https://huggingface.co/kandinskylab/Kandinsky-ImageSR-2.0-INT8-ConvRot) release, MIT) uses the [FLUX.1](https://huggingface.co/black-forest-labs/FLUX.1-schnell) autoencoder (Black Forest Labs, Apache-2.0). See [NOTICE](NOTICE) for these and the other third-party notices; the app lists them in **Settings ▸ About**.
