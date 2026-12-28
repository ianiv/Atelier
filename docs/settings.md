# Settings

Open **Atelier ▸ Settings** (⌘,).

**On iPad**, Settings is the gear button at the top of the sidebar (or ⌘, with a keyboard), and opens as a sheet. It has the Models, Images, Performance and Compute tabs; Agents is Mac only.

## Models

### Models directory

The folder Atelier reads models and LoRAs from, and downloads and imports into unless you choose another. Click **Choose…** or type a path, then **Apply**. When it's never been set, Atelier uses `~/Documents/Models`, or the folder in the `DRAWTHINGS_MODELS_DIR` environment variable. To share models with Draw Things, use [Import from Draw Things](#import-from-draw-things), since macOS only lets Atelier read Draw Things' own folder once you've chosen it there or with **Choose…**.

**On iPad** there's no path to type. Settings shows the folder as the Files app names it, such as **On My iPad ▸ Atelier ▸ Models (Default)**. **Choose…** picks any folder Files can reach (iCloud Drive, another app's folder, an external drive), and **Use Default** goes back to the Models folder in Atelier's own folder. If a chosen folder can't be reached, for example on a disconnected drive, Settings says so.

### Additional model folders

More folders Atelier reads models and LoRAs from, such as a second drive or another app's models folder. Click **Add Folder…** to add one and the minus button to stop using it (its files stay where they are). Models and LoRAs from every folder can be picked in Create, and LoRAs listed in any folder's `atelier-models.json` or `custom_lora.json` show up in the LoRAs screen. Downloads and imports go to the models directory above unless you pick another folder in **Add To** on the [Models screen](models-and-loras.md#choosing-where-new-models-go). To move a model or LoRA to another folder, use **Move To** in the [Models or LoRAs screen](models-and-loras.md#moving-between-folders).

When the same file name is in more than one folder, Atelier loads the copy on an internal drive, which is faster (folders in iCloud Drive or another cloud storage service don't count as internal, since their files may have to download first); among folders on the same kind of drive it uses the models directory first, then the additional folders in the order listed. This only changes which copy is read: new downloads and imports still go where they did before. A folder that can't be reached, for example on a disconnected drive, is marked **Not available** and skipped; Atelier picks it up again within a few seconds of the drive being reconnected. If the model you had picked was on that drive, it's picked again when the drive comes back.

### Import from Draw Things

**Import from Draw Things…** shares the folders that hold Draw Things' models, keeps a read-only copy of its model lists in sync, and brings over its saved configurations and projects. It shows what it found with a checkbox for each, and nothing changes until you click **Import**. Control nets, textual inversions and scripts stay behind for now. See [Getting started](getting-started.md#import-from-draw-things).

**Sync from Draw Things** reads Draw Things' model lists again now; the line under it says what the last sync changed, or which list it couldn't read. On a Mac, macOS doesn't let Atelier read inside Draw Things' own folder until you choose that folder yourself: if it hasn't yet, the line says so, and the button opens a panel at Draw Things' Documents folder. Choose it, and the sync runs. It's available once Atelier knows Draw Things' folder. See [Keeping in sync with Draw Things](getting-started.md#keeping-in-sync-with-draw-things).

### Hugging Face

A Hugging Face token lets [Import from a Hugging Face link](models-and-loras.md#importing-from-a-hugging-face-link) download from gated and private repos. Create a read token at [huggingface.co/settings/tokens](https://huggingface.co/settings/tokens), paste it and click **Save**; **Status** says which account it signs in as, or that Hugging Face rejected it. **Remove** deletes it. The token is kept in the Keychain and sent only to huggingface.co and hf.co, never to the servers downloads are redirected to. Public repos don't need one.

## Images

### Saved images

**Include Generation Settings in Saved Images** (on by default) embeds the prompt, negative prompt, model, seed and settings in images you export, save from the canvas or drag out of Atelier. They're written the way Draw Things writes them, so either app can load them back (in Atelier, with **Load Settings from Image**). Videos carry them too, in the MP4's description and comment. Turn it off to save plain images and videos.

**Export Refined Images At** picks the size of images that hold more detail than their own pixels, such as a region refined zoomed in (see [Refining part of an image](creating-images.md#refining-part-of-an-image)) or an image upscaled in Draw Things. **Full Detail** (the default) exports, copies, drags, saves to Photos and writes to the output folder at that detail, larger than the image; **Image Size** at the size the canvas and History show. Other images are the same either way.

**Video Format** is the codec videos are saved with, always as MP4: **H.264** (the default) plays everywhere; **HEVC** makes smaller files.

### Output folder

**Save Generated Images to Output Folder** (off by default) also writes every new image to a folder of your choice as a PNG (and every video as an MP4), as Draw Things' output folder setting does. Each file is named like an export ("Project 12-1234567.png": the project, the image's step and its seed), and a number is added rather than replacing a file that's already there. With **Include Generation Settings in Saved Images** on, the files carry their settings too.

**Output folder** is the folder used. Type a path or click **Choose…**. When it's never been set, it's `~/Pictures/Atelier/Output/`. It can be on an external drive; if the folder can't be written (the drive isn't connected, say), the image is still saved in the project and the status bar says it didn't reach the folder.

**On iPad**, the output folder works like the models folder above: **Choose…** and **Use Default**, and the default is **On My iPad ▸ Atelier ▸ Atelier ▸ Output**.

Each project can turn saving on or off for itself and use its own folder, from **Output Folder…** in the project menu (see [Projects](history.md#projects)). Projects follow these settings until you change that.

### Notifications

**Notify When Generations Finish** (on by default) badges Atelier's icon and posts a notification when an image or video finishes while Atelier is in the background. Turn it off for neither. See [Notifications](#notifications).

### Sleep

**Keep Mac Awake While Generating** (on by default, Mac only) stops your Mac from sleeping on its own while Atelier is running a job: an image or video, an upscale or export, or a job on a paired server. The screen can still turn off. Turn it off to let your Mac sleep as usual. A Mac running a paired device's job stays awake while that job runs, whatever this setting says.

## Performance

These match Draw Things' Machine Settings. **Automatic** uses what the engine picks for your Mac, shown in brackets. Changes apply from the next generation.

| Setting | What it does |
| --- | --- |
| JIT Weights Loading | Loads weights only when they're needed. Saves memory on smaller Macs at some cost in speed. |
| Weights Cache Size | Keeps model weights in memory so large models reload in under a second instead of several. Lower it to use less memory; Off disables it. |
| Metal Flash Attention | Faster attention on Apple silicon. Quantized attention is faster still on M5 and later. |
| Use Apple Neural Engine for 8-bit S Models | Runs 8-bit S models on the Neural Engine. Usually faster on M4; on M5 often slower but more power efficient. |
| Merge LoRA | Merging LoRA weights into the model is 10–30% faster. **Always** merges only on full-precision models: quantized (8-bit, 4-bit) models run LoRAs separately, since merging would turn their weights back into full-size ones (far more memory, often swapping) and squeezing the merged weights back to 8-bit loses most of the LoRA. A model whose LoRAs can't run separately still merges. |
| Use High Resolution Preview When Possible | Sharper step previews, decoded on the Neural Engine when it can, so it rarely slows generation. Off shows a quicker low-resolution preview. |

**Weights Cache Size** is what makes the second run with a model faster than the first: the model and its text encoder stay in memory between runs, so changing the prompt, the settings or the pixels on the canvas doesn't reload them from disk. A few things still reload:

- A model bigger than the cache always reloads, every run. Raise the size if you want a big model to stay in memory, at the cost of that memory.
- LoRAs merged into the model (**Merge LoRA**) aren't cached, so a run with a merged LoRA reads the model again.
- When the cache is full, the smallest models go first to make room.
- SD 1.x, SD 2 and SDXL models are kept in memory separately, not in this cache. They reload when canvas or moodboard images are added, removed or resized since the last run.
- FLUX.3 reloads its own weights, and only its own, when references are switched on or off: going from a run with no canvas or moodboard images to one with them, or back. Other models stay loaded.

## Compute

Lets paired devices run jobs on this one, and lists the servers this one can use. Sign in to Tailscale, set which networks to accept connections from, pair and remove devices, and add servers here. See [Running jobs on another device](remote.md), which also covers the port and what Status says when it's taken.

## Agents

Lets Claude Code, Codex, Gemini CLI, Cursor, VS Code and other MCP clients on this Mac generate images with your models, and read and change the Create screen's prompt and settings. Pick your agent to see how to connect it. See [Atelier for agents (MCP)](../MCP.md).

**Access** is **This Mac only** (the default) or **Local network**, which lets agents on other computers on your local network or tailnet connect too. With Local network, **Require Token** (on by default) makes them send the token shown below it (**Show**, **Copy**, **Regenerate**); agents on this Mac never need it. Agents on other devices can't read or write files on this Mac: they send images inline and get results inline. Use Local network only on a network you trust; elsewhere, turn on HTTPS and keep the token on (see [Before you turn on Local network](../MCP.md#before-you-turn-on-local-network)). **Encryption ▸ HTTPS** serves other devices over HTTPS with a Tailscale certificate or one you import; see [Certificates for HTTPS](certificates.md) for making one and having agents trust it. **Address** under Connect an Agent picks which of this Mac's addresses the setup uses. See [From another device](../MCP.md#from-another-device). For the Port and HTTPS Port, and what Status and **Try Again** do when a port is taken, see [Turn it on](../MCP.md#turn-it-on) and [HTTPS](../MCP.md#https).

**Gallery App ▸ Gallery app** (off by default) lets the Atelier Gallery app on an iPhone browse and download your projects' images and set their star ratings (nothing else), over HTTPS at Atelier's Tailscale name (Access on Local network, HTTPS on Tailscale certificate). It has its own **Gallery Token** (**Show**, **Copy**, **Regenerate**), separate from the MCP token, and **Show Pairing Code…** shows the QR code the phone scans. See [Gallery app (iPhone)](../MCP.md#gallery-app-iphone).

## Where Atelier keeps things

| What | Where |
| --- | --- |
| Projects (your images and their settings) | `~/Pictures/Atelier/Projects/` |
| Models, LoRAs, Atelier's model list (`atelier-models.json`), Draw Things' lists (`custom.json`, `custom_lora.json`, read only) | Your models directory (and any additional model folders) |
| The last copy read of each Draw Things list | `~/Library/Application Support/Atelier/Draw Things Lists/` |
| Presets and inspector layouts | `~/Library/Application Support/Atelier/` (the Presets and inspector menus have Show Folder items) |
| Images saved to the output folder | `~/Pictures/Atelier/Output/`, or the folder you set (in Settings or for a project) |
| Moodboard images | `~/Library/Application Support/Atelier/Moodboard/` |
| The audio file for video models | `~/Library/Application Support/Atelier/Audio/` |
| Videos written for playing and exporting | `~/Library/Caches/Atelier/Clips/` (made again from the project when needed) |
| GPU programs compiled for the sizes you've used | `~/Library/Caches/Atelier/Pipelines/` (compiled again when needed; the oldest go when they take up too much room) |

On iPad, projects and the default output folder are in **On My iPad ▸ Atelier ▸ Atelier** and models are in **On My iPad ▸ Atelier ▸ Models**, both visible in the Files app. Presets, layouts and the moodboard are kept inside the app.

## Notifications

When an image or video finishes while Atelier is in the background, it posts a notification and puts a count on the app's icon, cleared when you come back. The first time, macOS (or iPadOS) asks whether Atelier may show notifications and badges; you can change either later in System Settings ▸ Notifications (on iPad, Settings ▸ Notifications).

To stop them, turn off **Notify When Generations Finish** in Settings ▸ Images (on by default). Atelier then neither badges its icon nor posts notifications, and doesn't ask for permission.
