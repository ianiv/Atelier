# Getting started

## What you need

- A Mac with Apple silicon running macOS 26 or later. Image models are large, so more memory lets you run bigger models and keep them loaded between runs.
- Xcode, only if you build the app yourself.
- Disk space for models. A single model is typically 5 to 20 GB, so many people keep them on an external drive.
- Optional: Draw Things installed in `/Applications`. The build copies its small preview decoders from it to show sharp step-by-step previews. Without it Atelier still works and shows lower-resolution previews.

## Download and install

1. Download the latest `Atelier-<version>.zip` from [Releases](https://github.com/ianiv/Atelier/releases/latest).
2. Open the zip and drag Atelier to your Applications folder. If an older Atelier is there, replace it.

From version 0.3 on, Atelier keeps itself up to date: it checks for a new version once a day and asks before installing it. To check now, choose Atelier ▸ Check for Updates….

Release builds don't include Draw Things' preview decoders, so step-by-step previews are lower resolution than in a build made on a Mac with Draw Things installed.

## Build and install

1. Clone the repository and open a Terminal in it.
2. Run `Scripts/build.sh Release`. The first build fetches the engine packages and takes a while. The app ends up at `build/Atelier.app`.
3. If an older Atelier is in `/Applications`, move it to the Trash first. Copying over an existing app bundle breaks its code signature.
4. Copy the new app into place: `ditto build/Atelier.app /Applications/Atelier.app`.

You can also open `Atelier.xcodeproj` in Xcode and run the Atelier scheme.

Builds stay in `build/`, a link to `build.noindex/`, which keeps them out of Spotlight. The scripts also keep them out of Open With, so only the installed app shows there. If old copies still show up, run `Scripts/clean-builds.sh`. It also deletes Xcode's own build folder for Atelier. Add `--all` to delete the build caches in `build/` too, which makes the next build a full one.

### Code formatting

The Swift code is formatted with [SwiftFormat](https://github.com/nicklockwood/SwiftFormat), set up in `.swiftformat`. If you change the code, install it with `brew install swiftformat` and run `Scripts/install-hooks.sh` once: a pre-commit hook then formats the Swift files you commit. To format everything, run `swiftformat .` from the repository root.

### Code signing

You don't need an Apple developer account to build Atelier. By default the app is signed to run locally on your Mac (the settings are in `Config/Atelier.xcconfig`).

Because a locally signed app looks like a new app to macOS after each build, macOS may ask again for permissions, such as access to an external drive. To sign with your own developer team instead, create `Config/Local.xcconfig` with these two lines:

```
CODE_SIGN_IDENTITY = Apple Development
DEVELOPMENT_TEAM = YOURTEAMID
```

Replace `YOURTEAMID` with your team ID, which is shown in Xcode under **Settings ▸ Accounts** and on the Membership page of your Apple Developer account. `Config/Local.xcconfig` is ignored by git, so your team ID stays out of the repository. Use this file rather than the Signing & Capabilities tab in Xcode, which writes the team into the project file.

## Tailscale in your own build

Atelier can join your tailnet by itself ([Running jobs on another device](remote.md#tailscale-without-the-tailscale-app)) using Tailscale's library, which is built separately so a plain build doesn't need Go. To include it, install Go and run the script once, then build as usual:

```bash
brew install go
Scripts/build-tailscale.sh
```

It takes a few minutes and adds about 25 MB to the app. Without it, Atelier builds and runs the same, and Settings ▸ Compute says Tailscale isn't in this build. Run it again when you pull a version that uses a newer Tailscale library.

`Scripts/build-tailscale.sh --update` moves to the newest version of the library, builds it and lists what to test. Only a release (`Scripts/set-version.sh` and `Scripts/release.sh`) needs the newest one; other builds never check.

## Atelier on iPad

An iPad version is in development, built from the same code as the Mac app; there's no download yet, so you build and install it from Xcode. It needs an iPad with an M1 chip or newer running iPadOS 27; how fast it generates depends on the chip and its memory.

There's no download yet; build and install it from Xcode:

1. Set your team in `Config/Local.xcconfig` (see [Code signing](#code-signing)) and sign in to your Apple account in Xcode under **Settings ▸ Accounts**. An iPad build has to be signed to install, and the first build from Xcode registers the app with the extra-memory capabilities it uses (Increased Memory Limit and Extended Virtual Addressing).
2. Connect the iPad, open `Atelier.xcodeproj`, choose your iPad as the run destination and run the Atelier scheme. From Terminal, `Scripts/build.sh Debug ipad` builds it and `Scripts/build.sh Debug ipad-sim` builds it for the iPad simulator.
3. Copy models in with the Files app: Atelier's folder under **On My iPad** has a **Models** folder. Copy the model files there from your Mac's models folder, or download models in **Models**.

On iPad:

- Images are saved in **On My iPad ▸ Atelier ▸ Atelier**, and models are in **On My iPad ▸ Atelier ▸ Models**.
- Settings is the gear button at the top of the sidebar. In **Models** and **Images**, **Choose…** picks a models or output folder anywhere Files can reach (another app's folder, iCloud Drive, an external drive), and **Use Default** goes back to Atelier's own folder. Settings shows where the folder is, and warns when a chosen folder can't be reached, for example on a disconnected drive.
- The queue keeps running when you switch away from Atelier, on iPads that can use the GPU in the background. If iPadOS stops it or the iPad can't do this, it pauses and picks up again when you come back. The screen stays awake while an image is being made.
- Agents (the MCP server) and scripted runs are Mac only.

## Choose your models folder

Atelier uses the same model files as Draw Things. By default it looks in `~/Documents/Models` (or the folder in the `DRAWTHINGS_MODELS_DIR` environment variable, if set).

To use another folder, for example one on an external drive (for the folder Draw Things already uses, see [Import from Draw Things](#import-from-draw-things)):

1. Open **Atelier ▸ Settings** (⌘,) and click the **Models** tab.
2. Next to **Models directory**, click **Choose…** and pick the folder, or type its path.
3. Click **Apply**.

Models you already downloaded in Draw Things show up right away, along with the models and LoRAs you imported there (Draw Things lists them in `custom.json` and `custom_lora.json`, which Atelier reads but never changes).

If the folder is empty, go to **Models** in the sidebar and download one. See [Models and LoRAs](models-and-loras.md).

## Import from Draw Things

If Draw Things has run on this Mac, Atelier offers to import from it the first time it opens. You can also do it any time from **Settings ▸ Models ▸ Import from Draw Things…**. On iPad there's no first-launch offer, since apps can't see each other, but the Settings button works there too, with any folder Files can reach.

1. Click **Choose Folder…**. macOS doesn't let Atelier read Draw Things' folder until you choose it yourself, and it doesn't ask, so this step can't be skipped. The panel may open somewhere else: press ⌘⇧G and paste `~/Library/Containers/com.liuliu.draw-things/Data/Documents`, then click **Open**. You can also drop the folder on the sheet.
2. Atelier looks through the folder and shows what it found. Nothing has changed yet. If Draw Things keeps its models on another drive, its own Models folder will look almost empty: click **Add Another Folder…** and choose that drive's folder, so everything imports together. Keep Draw Things' Documents folder in the list either way, because that's where it lists the models you imported (`custom.json`), even when their files are on the other drive. Without that list, Atelier can't tell what those files are.
3. Tick what you want, then click **Import**:
   - **Models Folders**: the folders with model files are shared, not copied. The first becomes Atelier's models folder if you hadn't downloaded anything yet; otherwise they're added as [additional folders](settings.md#additional-model-folders). A folder with Draw Things' model lists (`custom.json`, `custom_lora.json`) isn't shared for that alone: Atelier keeps a read-only copy of its lists in sync instead, and lists each model and LoRA in them whose file is in one of its models folders.
   - **Saved Configurations** become [presets](creating-images.md). A configuration is matched to a preset by name: one that's already here unchanged is skipped, and for one whose settings or model differ, Atelier asks whether to **Replace** the preset, **Keep Both** (the import is saved as “Name 2”) or **Skip** it. Their negative prompts stay behind, since presets hold settings only.
   - **Projects** are copied into Atelier's projects folder and the originals stay where they are. Quit Draw Things first so they copy complete. A large project can take a while to copy to another drive.

Control nets, textual inversions and scripts aren't imported yet.

### Keeping in sync with Draw Things

Atelier never changes Draw Things' lists. It keeps its own list, `atelier-models.json`, in each models folder, for the models and LoRAs you import, list or rename in Atelier. The first time it reads a models folder, it copies the entries of that folder's `custom.json` and `custom_lora.json` into it; from then on its copies win, so renaming or removing one of those in Draw Things doesn't change it in Atelier.

Changes Draw Things makes to its lists come over by themselves: at launch, when you switch back to Atelier, and within seconds while it's open (Draw Things' own folder is only looked at at launch and when you switch back, so macOS doesn't ask about it over and over). A rename comes over once Atelier has read the list successfully. An entry Draw Things removes from its list stays in Atelier, as it was, while its file is in one of Atelier's models folders, and goes when the file does. **Settings ▸ Models ▸ Sync from Draw Things** reads every list again now; the line under it says what the last sync changed, or which list it couldn't read and from when the copy it's showing instead is. The button is available once Atelier knows Draw Things' folder: after an import, or when Draw Things' own Models folder is one of Atelier's models folders. If macOS hasn't let Atelier read Draw Things' own folder yet, the line says so and the button opens a panel at its Documents folder: choose it to allow it, and the sync runs.

A model or LoRA from Draw Things' list shows only while its file is in one of Atelier's models folders, so its models on a disconnected drive come back with the drive.

**Model Files Atelier Can't Match** lists anything in the models folder that no catalog or `custom.json` explains, with the reason and a way to import it. See [Models and LoRAs](models-and-loras.md#model-files-atelier-cant-match).

## Make your first image

1. Click **Create** in the sidebar.
2. Pick a model from the **Model** menu in the toolbar. Atelier loads its recommended settings (steps, guidance, sampler and so on) for you.
3. Type a prompt in the box under the canvas, for example "a lighthouse at dusk, watercolor".
4. Press Return or click **Generate** (⌘↩).

The canvas shows a preview at each step and a progress bar. Press Esc or click **Stop** to cancel. When the image is done, the status bar says which project it was saved to; click **Show in History** to see it there.

For a quick test, lower **Steps** in the inspector on the right. Fewer steps is faster but rougher.

Next: [Creating images](creating-images.md).
