# Atelier user guide

1. [Getting started](getting-started.md): what you need, building and installing the app, pointing it at your models, and making your first image.
2. [Creating images](creating-images.md): the Create screen, the prompt, size and seed, the settings inspector, presets, image to image, the moodboard and upscaling images.
3. [Styles](styles.md): prompt templates your prompt is written into, with a box per tag and defaults, the Styles screen, thumbnails, and style libraries: self-contained web pages that browse styles and write prompts in any browser, and import back into Atelier.
4. [Making videos](video.md): video models, length, starting from an image, audio, watching and reusing videos, and upscaling them.
5. [Putting videos together](video-editor.md): the Video Editor, trimming, splitting and crossfading clips, continuing from any frame, and exporting one longer video.
6. [The queue](queue.md): queuing images while one runs, making several at once, pausing, reordering and cancelling, and upscaled video exports.
7. [History and projects](history.md): browsing what you made, reusing settings, exporting and deleting, and switching projects.
8. [Editing images](editing.md): the Edit screen's film grain, saved looks (profiles) and Match Reference, color matching, grade, LUTs, halation and vignette, comparing, and saving edits you can open again.
9. [Models and LoRAs](models-and-loras.md): downloading models, importing checkpoints and LoRAs, making 8-bit copies of MOSS models, and merging LoRAs into a model.
10. [Settings](settings.md): the models folder, the output folder and the performance options.
11. [Running jobs on another device](remote.md): pairing your devices, sending images, videos, upscales and exports to another Mac or iPad over Tailscale or any network, and what a paired device can see.
12. [Atelier for agents (MCP)](../MCP.md): letting Claude Code and other agents generate images and videos with your models, and work on the Create screen with you (Mac only).
    - [Skills](../MCP.md#skills): instructions you write for agents, and the Skills screen where you make and edit them (Mac only).
13. [Certificates for HTTPS](certificates.md): keeping the MCP server safe on your network, getting a Tailscale certificate or making your own (mkcert, OpenSSL, a company CA), and having agents trust it.

In the app, the **?** button at the right of each screen's toolbar opens that screen's page, and Help ▸ Atelier Help (⌘?) opens this one.

The iPad version works the same way, with a few differences noted under "On iPad" in each page; see [Atelier on iPad](getting-started.md#atelier-on-ipad) to build and install it.

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| ⌘↩ or Return in the prompt | Generate |
| ⌥↩ in the prompt | New line |
| Esc | Stop the running image (the queue goes on) |
| ⌘L | Focus the prompt |
| ⌘R | Roll a new seed |
| ⌘↑ / ⌘↓ | Previous / next recent prompt |
| ⌘O | Open an image onto the canvas |
| ⇧⌘O | Open an image from Photos onto the canvas |
| ⌥⌘O / ⌥⇧⌘O | Open a video from a file / from Photos |
| ⇧⌘V | Paste an image onto the canvas |
| ⇧⌘N | New sketch |
| ⌥⌘L | Load settings from the image or video on the canvas |
| ⇧⌘⌫ | Clear the canvas |
| ⌥⌘C / ⌥⌘V | Copy / paste the canvas mask |
| ⌘+ / ⌘− | Zoom the canvas (or the Video Editor's track) in / out |
| ⌘9 | Zoom to fit |
| ⌘F | Zoom to fill |
| Space, ← / →, J / K / L | Video Editor: play or pause, step a frame, play backwards / pause / play |
| ⌘B | Video Editor: split the clip at the playhead |
| ⌘0 | Actual size |
| ⌥⌘I | Show or hide the inspector |
| ⌥⌘B | Show or hide the moodboard |
| ⌘, | Settings |
| ⌘? | Open this guide |

On iPad, the same shortcuts work with a hardware keyboard.

## Credits

**Settings ▸ About** shows Atelier's version and license and the open-source work it builds on; [NOTICE](../NOTICE) has the full notices.
