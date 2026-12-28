# Making videos

Pick a video model in Create and the same screen makes videos: the prompt, inspector, canvas, moodboard, queue and History all work as they do for images. There's no separate mode to switch on.

## Video models

| Family | What it takes | Sound |
| --- | --- | --- |
| LTX-2, LTX-2.3 | The prompt; in Edit mode, the canvas as the first frame | Makes its own soundtrack |
| MiniMax H3 (FL2VA) | The canvas as the first frame and the first moodboard image as the last (with an empty canvas, the first two moodboard images) | Makes its own soundtrack |
| MiniMax H3 (Ref2VA), FastH3 Omni | The canvas and moodboard images as references, a clip from History as a [reference video](#reference-video-minimax-h3-ref2va), and an audio file | Makes its own soundtrack, drawing on the audio you give it |
| Wan 2.1, Wan 2.2, SkyReels, Hunyuan Video | The prompt (T2V models); the canvas as the first frame (I2V models) | None |
| Stable Video Diffusion | An image to animate | None |
| LongCat Video Avatar | An image and a voice to lip-sync to | Keeps the voice you give it |

FastH3 Omni is a fast MiniMax H3 Ref2VA: it starts at 1280×768, 8 steps and guidance 1.

Video models take another [VAE](creating-images.md#vae) as image models do: it decodes every frame, and when the file has an encoder it also encodes the first frame (and last, or references) you give the model. Only files of the model's own kind are offered, so Wan 2.1's VAE goes with Wan 2.1, Qwen Image and the other models built on it, and LTX-2.3's with LTX-2.3. To add one, [import](models-and-loras.md#importing-a-vae) it: a file in Draw Things' format (`.ckpt`) is copied, and the `.safetensors` files listed there are converted. For MiniMax H3 the VAE also makes the sound: a video VAE file keeps the model's own audio VAE, and an audio VAE file (such as lovartai's H3-VAE-MT audio VAE) changes only the sound.

### HyperFlow H3 Flash

[HyperFlow H3 Flash](https://huggingface.co/VideoRebirthAI/hyperflow-h3-flash) is a compressed MiniMax H3 (FL2VA or Ref2VA) that makes a clip in a few steps. It isn't in the catalog: you convert its GGUF file and import it.

1. Download a GGUF from the `fl2va_gguf` or `ref2va_gguf` folder (Q8_0 is about 15 GB) and that folder's partner `config.json` from `fl2va_int8_convrot` or `ref2va_int8_convrot`.
2. Convert it with `Scripts/hyperflow/hyperflow_gguf_to_safetensors.py` from the engine fork (needs Python with `gguf` and `numpy`):
   `python hyperflow_gguf_to_safetensors.py <file>.gguf hyperflow_h3_flash_fl2va.safetensors --config config.json` for FL2VA, or `… hyperflow_h3_flash_ref2va.safetensors …` for Ref2VA. Keep `hyperflow` in the output name: Atelier's defaults for it go by that. The result is about 28 GB.
3. Import the `.safetensors` file in **Models** (see [Importing a checkpoint](models-and-loras.md#importing-a-checkpoint)). The import sheet shows **Model: FL2VA** or **Ref2VA**, detected from the weights whatever the file is called. It uses the MiniMax H3 text encoder and VAE.
4. Select it in **Models** and click **Make 8-bit S Copy** (see [Make 8-bit Copy](models-and-loras.md#make-8-bit-copy-moss-minimax-h3-longcat-and-ideogram-4-models)). The copy is about half the size and needs half the memory; use it in Create and move the full-precision one to the Trash if you like.

It starts at 1344×768, 124 frames, 6 steps, guidance 1 and shift 12. It's trained for exactly 4, 6 or 8 steps (4 is fastest, 8 best) and always runs its own sampler on those steps; any other step count falls back to a plain linear schedule and looks worse. Leave guidance at 1 and the negative prompt empty.

The weights are under the MiniMax H3 Community License: it doesn't cover the EU, the UK, South Korea or the US without MiniMax's permission, and asks that what you share be marked as AI-generated.

LongCat starts at 832×512, 8 steps, guidance 1 and 93 frames (3.7 seconds at 25 fps). It always runs at guidance 1, and the audio is cut or padded to the clip's length. It also needs the 1.3 GB Whisper voice encoder, which downloads with it.

### LongCat-Video Avatar 1.6

[LongCat-Video Avatar 1.6](https://huggingface.co/meituan-longcat/LongCat-Video-Avatar-1.6) (MIT) is listed beside 1.5 as **LongCat-Video Avatar 1.6 (8-bit S)**. It comes as two files that download together: Meituan distilled 1.6 in two halves, one for the first four of its eight steps and one for the last four, and the second half (**LongCat-Video Avatar 1.6 OPSD (8-bit S)**) is set as its **Refiner**, with **Refiner Start** at 0.10, the value that hands over after step 4 at Shift 7. If you change the steps or Shift, the hand-over moves with them. Leave the refiner on: without it the first half runs all eight steps. The OPSD file only appears in the Refiner setting, not in the model picker or the Models list; it downloads and stays with the first half. If it's missing, a run says so instead of quietly running without it, and its row in Models offers **Download Missing File**. Moving or deleting 1.6 in Models moves or deletes the OPSD file with it. Switching to another model takes the OPSD refiner off; switching to 1.6 puts it back.

1.6 starts with 1.5's settings. Unlike 1.5, it hears the voice at the level you give it: 1.5 evens out the loudness of the audio first, 1.6 doesn't, so a very quiet or very loud recording may lip-sync less well. The files are Atelier's own conversion (`Scripts/longcat-avatar-merge.py` merges each half into the base model) and download from Hugging Face rather than Draw Things' server.

Download them from **Models** like any other model. They're large, and a video takes minutes, not seconds.

## Length

The inspector's **Video** layout (from the menu at the top of the inspector) shows what most videos need: length, the second pass, the refiner, TeaCache, Sol Attention (MiniMax H3) and tiled decoding, with the rest one search away.


The inspector's **Video** section starts with **Length**: the number of frames, with how many seconds that plays for beside it. Each model only takes some frame counts (LTX one more than a multiple of 8, Wan one more than a multiple of 4, MiniMax H3 5 plus a multiple of 17), so the length snaps to the nearest one, and the stepper moves between them. Videos play at the rate the model was trained at (25 frames a second for LTX, 24 for MiniMax H3, 16 for Wan 2.1).

Longer and larger videos take much longer and need much more memory. Try a short, small one first.

MiniMax H3 models (including FastH3 Omni and HyperFlow H3 Flash) always decode in 256-pixel tiles, whatever the Tiled Decoding tile size says: larger tiles leave a grid of small blocks over the video.

## Starting from an image

- **First frame.** With a model that takes one, put an image on the canvas and switch to **Edit**, as you would to edit an image. The video starts from what's inside the frame.
- **Last frame (MiniMax H3 FL2VA).** The moodboard column is titled **Last Frame**: the first image on it is where the video ends. With nothing on the canvas, or in Generate mode (which leaves the canvas out), it's titled **First & Last Frame**: its first image is where the video starts and its second where it ends (one image alone is only the start).
- **References (MiniMax H3 Ref2VA).** The column is titled **References**, and each image says which picture it is. In Edit mode the canvas is Picture 1 and the moodboard images follow. Refer to them in the prompt as `<Picture 1>`, `<Picture 2>` and so on. The distilled Ref2VA models (FastH3 Omni, Pika H3 Flex and HyperFlow H3 Flash Ref2VA) need at least one reference image, referred to in the prompt; without one they don't make a video.

## Reference video (MiniMax H3 Ref2VA)

MiniMax H3 Ref2VA models (FastH3 Omni and HyperFlow H3 Flash Ref2VA too) can follow a clip, its motion, camera or performance, as well as pictures. Open a video from History so it plays on the canvas (one you made, or one [brought in from outside](#videos-from-outside)), and switch to **Edit**: the canvas's badge says **Video 1** (**Audio 1 · Video 1** when its sound goes in too, below), and the clip is the reference video. Refer to it in the prompt as `<Video 1>`. More clips and audio files can go on the moodboard ([Several references](#several-references)). The moodboard images are then Picture 1, Picture 2 and so on, since the canvas holds no picture.

- The clip is read from its start at H3's 24 fps, as MiniMax's own pipeline reads one: up to the new video's length, then down to the nearest count the model takes whole (22, 39, 56, …). A clip shorter than the new video is a shorter reference; it's never padded. MiniMax H3 takes reference clips of 2 to 15 seconds: a shorter or longer clip, or one wider than 4:1 or taller than 1:4, can't be one, and Generate says so.
- A clip with sound goes in with its sound, as MiniMax's own server takes a reference video: the clip is `<Video 1>` and its sound `<Audio 1>`, so the new video can follow its voices and sounds. Turn off **Use Clip's Sound** (in the inspector's Video section) to use the clip's pictures only. A clip without sound isn't affected.
- The clip keeps its own shape: its frames are resized onto MiniMax's canvas for that shape, whatever the output size, so nothing is cropped. That's a 768-pixel short edge, made smaller for shapes wider than about 1.75:1 so the frame stays within 768 × 1344 pixels, with sides in multiples of 32. A clip wider than 4:1 or taller than 1:4 can't be a reference, and Generate says so.
- The new video is made from noise, with the clip only as its reference: **Strength** must be 100%, and **Length** at least 22 frames.
- It can go with an audio file in the **Audio** box, as MiniMax's Ref2VA takes video and audio references together. The Audio box is always the last reference: `<Audio 2>` after a clip's sound, `<Audio 1>` when the clip has none or Use Clip's Sound is off. The audio is a reference too: the model draws a voice or sound from it as it makes the video's own soundtrack, rather than following it as the soundtrack. Audio references are 2 to 15 seconds.
- With the Strength or Length above, or a clip it can't take, Generate is disabled and the status bar (and the badge, in orange) says why.
- The new video follows the clip in History, but isn't recorded as made from it: **Use Settings** brings back its prompt, settings and moodboard (its pictures, clips and audio files), not the canvas clip.
- The queue keeps which clip, not its frames: they're read when the job starts, so a clip deleted while the job waits stops it with a message.
- A video from outside is read from its file the same way, upright and in SDR.

### Several references

MiniMax H3 Ref2VA takes up to 3 reference videos, 3 audio files and 9 pictures (12 files in all). Beyond the canvas's clip and the Audio box, the others go on the moodboard column, which is titled **References** for these models:

- **Videos.** Choose **Add Videos…** from the column's **+** menu, drop video files on the column, or drag a video from History or the recent strip onto it. A video file is brought into the project first (as a drop on the canvas is, without changing the canvas or the step the next run follows); the moodboard then links to the project's clip rather than keeping a copy, so it's read when a run starts. A clip from another project says **Other project**, and one deleted since **Not in project**; neither is sent or counted.
- **Audio files.** Choose **Add Audio…**, or drop audio files on the column. Atelier keeps its own copy of each (files up to 120 seconds). **Paste** fills an empty Audio box first, then adds the rest as moodboard audio files, up to the 3 audio files Ref2VA takes in all.
- With another model the column keeps them, dimmed and marked **Not used**, and runs leave them out; **Add Videos…** and **Add Audio…** are unavailable.

The model reads its references in one order, which is what the prompt's labels count: the canvas (a clip in Edit, or the picture), then the moodboard from top to bottom, then the Audio box. Pictures are `<Picture 1>`, `<Picture 2>`, …; clips `<Video 1>`, `<Video 2>`, …; a clip's sound (with **Use Clip's Sound** on, and a clip that has sound) and each audio file share one counter: `<Audio 1>`, `<Audio 2>`, …. A clip with its sound takes both, written `<Audio 2>: <Video 2>` in the model's own prompt. Each reference is badged with its labels: the canvas's badge (**Audio 1 · Video 1**), the label under each moodboard entry (**Picture 1**, **Audio 2 · Video 2**, **Audio 3**) and the Audio box's title (**Audio 4**); the column title's tooltip lists them all in order. Reorder the moodboard and the numbers follow.

- Each clip and each audio file must be 2 to 15 seconds long at its source, and the clips, and separately the audio files, 15 seconds at most in all; a clip's sound doesn't count toward the audio files. Generate says which one breaks a rule.
- A clip is cut to the new video's length, as the canvas's clip is, and a reference audio file or clip sound is cut to the video's length too: only that much of it is heard.
- A clip whose file turns out to have no sound, though it was listed with some (its labels counted it), stops the run with a message rather than run under other labels: turn **Use Clip's Sound** off to use it without.
- History keeps a moodboard's clips and audio files: a Moodboard entry records them (a clip by its step, an audio file's sound in the project, once however many entries hold it), and opening the entry puts them back where they were. A video made with them records the references it took, so **Use Settings** puts them back too. One no longer there is left out, with a note.
- A queued video keeps its moodboard clips (by step) and its own copies of the audio files, across a quit too. Renaming the project keeps them. A job whose audio copy is gone at launch isn't brought back, with a message.

## Videos from outside

Drop a video file on the Create canvas, or choose **Open Video…** (⌥⌘O) or **Open Video from Photos…** (⌥⇧⌘O) (in the Image menu and the canvas's menu), and it joins the project: the status bar says **Copying video…** while it's copied in, then it's the current step and plays on the canvas. With MiniMax H3 Ref2VA selected the canvas switches to **Edit**, so the video is the [reference video](#reference-video-minimax-h3-ref2va). Bringing in another video, or switching projects, while one is still copying stops that one; nothing of it is left behind.

- History and the strip mark it **Imported**. Its first frame is its image, and it has no model or settings, so **Use Settings** is off.
- The file is kept as it is in the project's media folder, beside the project file (see [Projects](history.md#projects)). On the same drive it's a clone, which takes no extra space until one of the two copies changes. Deleting the video from History removes the file too.
- It plays with its sound, and **Copy Frame**, **Add Frame to Moodboard** and **Use This Frame as Input** take a frame from the file. **Save Video…**, drags and **Save to Photos** give the file itself (a `.mov` stays one).
- **Export Video…** saves it as it is or upscaled. **Upscale…** and the **Video Editor** don't take an imported video.

## Audio

Models that take an audio file show an **Audio** box at the top of the moodboard column. Drop an audio file on it, click **Choose Audio…**, or copy an audio file (or audio) and click **Paste** at the top of the moodboard column; a new file replaces the current one, and with several on the clipboard the first is used (for MiniMax H3 Ref2VA, Paste fills the box only when it's empty, and adds the rest to the moodboard, see [Several references](#several-references)). It shows the file's name, length and waveform. For MiniMax H3 Ref2VA, refer to it in the prompt by the label its title shows: `<Audio 1>`, or a later number when clips' sounds or moodboard audio files come first ([Several references](#several-references)); it takes files of 2 to 15 seconds. Each queued video keeps the audio it was given, and **Use Settings** on a video brings its audio back.

LTX and MiniMax H3 make a soundtrack with the video. It's saved with the video, plays with it and is in the files you export. For MiniMax H3 models, **Audio Shift** (next to Shift in the inspector) shifts the soundtrack's noise schedule the way Shift does the video's.

For MiniMax H3 models (including FastH3 and HyperFlow H3), **Sol Attention** (its own section, under TeaCache) switches the model to sparse attention from **Start Step** on. It's much faster on long or large videos, with a small quality cost; **Tau** sets how picky it is about what still gets full attention (higher is faster with more quality cost; lower is closer to full attention). It's off by default, as in Draw Things, and is saved with each video and in presets, so settings imported from Draw Things keep it. [MiniMax H3 Image](models-and-loras.md#minimax-h3-image) has it too.

## While it runs

The canvas shows the run's preview as it forms, and the status bar shows the step. The preview starts as a still of its first frame, since its few rough frames change completely every step and flicker and flash when played. Press **Play** at the bottom of the frame (shown while stopped or when the pointer is over the frame on Mac, always on iPad) to play it frame by frame, and **Stop** to go back to the still; Atelier remembers the choice for every run, across launches. Saving a long video takes a few seconds after the last step.

## Watching and reusing a video

A finished video waits on the canvas until you press Play, then loops. It plays from the MP4 Atelier writes for it just after it's saved, decoded by the video hardware, so it keeps its frame rate while another run is going. Until that file is written (a few seconds for a new video), or without it (after the caches are cleared, say), it plays from the frames in the project. The frames you take from it (below) always come from the project, at full quality. Right-click it for:

- **Save Video…**, **Save to Photos** and **Share** (the MP4, to AirDrop, Mail, Messages and other apps).
- **Use This Frame as Input**: pauses on the frame on screen and puts it on the canvas in Edit mode. The next run follows that frame. From the last frame, that continues the video; from any other frame, it starts a branch there. **Load Settings from Image** then loads the video's settings, whichever frame it is.
- **Use Last Frame as Input**: the same, from the last frame, to make the next part of a longer video.
- **Copy Frame** and **Add Frame to Moodboard**.
- **Load Settings from Video** (⌥⌘L, also in the **Image** menu): loads the video's prompt, negative prompt, model, seed and settings, and brings back its moodboard and audio file, as **Use Settings** does. The video stays on the canvas. It works while a run is going too: queued jobs keep what they were given, and **Generate** pressed straight after waits until the moodboard and audio are back. If the video's model isn't downloaded (or the server picked in **Run on** doesn't have it), the settings apply to the current model; if Atelier knows nothing about that model, not even from a server, the audio file can't be brought back (its sample rate isn't known) and the status bar says so. A file already in the **Audio** box then stays there and goes with the next run. Undo takes back the settings (when the model didn't change), not the prompts, seed, moodboard or audio. It's unavailable for a video brought in from outside, which has no settings.
- **Delete Video**: removes the video and all of its frames from the project, and from any timeline it's on, after asking, as in History. The canvas then shows the image that's now current.

While a video is on the canvas, Edit mode doesn't send it: pick a frame with one of the items above.

## In History

A video is one tile in History, with a film badge showing its length (and a speaker when it has sound). On the Mac, moving the pointer across the tile scrubs through its frames. The detail panel plays it and lists its length, frame count and frame rate. **Export Video…** saves it as an MP4, as it is or upscaled (see [Exporting videos](#exporting-videos)), and dragging it out of Atelier, or **Share**, sends the MP4. Use **Images / Videos** in the toolbar to show only one kind. **Add to Timeline** puts it on a timeline, to make a longer video from several (see [Putting videos together](video-editor.md)). Deleting a video deletes all of its frames.

Videos are stored in the project the way Draw Things stores them: one step per frame, plus the soundtrack, so Draw Things can open them too. That makes them large: a few seconds of video at 720p adds as much to the project file as a hundred images.

## Upscaling videos

To make a larger, sharper copy of a video, right-click it in History and choose **Upscale…**, click **Upscale…** in its detail panel, or, while it plays on the canvas, Control-click the canvas and choose **Upscale…**. Pick a method and a scale; the sheet shows the size it will make. Agents can queue the same upscale with the `upscale` tool (see [MCP.md](../MCP.md)).

Quality, ReCaVSR, SeedVR2 and H3 also offer **Max**: the largest size each makes in the video's shape (a 1280×720 video becomes 1792×1024 with Quality, 1920×1088 with ReCaVSR or SeedVR2, 3840×2160 with H3), for a video that 2× would make too large for them. Max is offered when it's larger than the video and than the other scales; Kandinsky and Fast scale only by their set amounts.

- **Quality** uses FlashVSR+, which restores the whole video as one stream, each part with the parts before it in view, so detail stays steady from frame to frame instead of shimmering. Pick **Turbo** (faster) or **Base** (slower, a little more detail). The first time, click **Download FlashVSR+** in the sheet: it downloads about 7 GB per version from Hugging Face into a **FlashVSR+** folder in the models folder. It makes videos up to 1920×1152 and takes a few seconds a frame.
- **ReCaVSR** restores the video with a large model (built on Wan2.2) a few frames at a time, reusing what it made for the frames before, so it stays steady too. Pick **Full** or **8-bit** weights: 8-bit uses about 3–4 GB less memory and looks nearly the same. The first time, click **Download ReCaVSR** (about 10.8 GB from Hugging Face, into a **ReCaVSR** folder in the models folder); for 8-bit, then click **Make 8-bit Copy**, which writes a 5.7 GB copy beside it in about a minute (stopping it keeps what's written, and the next copy carries on). If you already have an 8-bit copy, **Import 8-bit Copy…** brings it in without the big download (see [Getting ReCaVSR](#getting-recavsr)). It makes videos up to 1920×1088, about 0.6 s a frame at 1280×720 and 1.3 s at 1920×1080 on an M5 Max, and uses a lot of memory: about 23 GB at 720p and 30 GB at 1080p with 8-bit (27 and 33 GB full). It runs on a Mac: on an iPad, choose a paired Mac that has it in **Run on** (see [On another device](#on-another-device)); with the iPad itself as the target, ReCaVSR is shown but can't be picked. It upscales videos, not images.
- **Kandinsky** uses Kandinsky 6.0 VSR 2.0 (Kandinsky Lab), a video diffusion model that restores and invents detail a tile at a time in two steps, 121 frames at a time with crossfades between them. It's stronger than Quality, ReCaVSR and Fast on soft, low-resolution video, and by far the slowest: about 11–12 minutes for a 5-second clip (120 frames) at 768×512 → 1536×1024 on an M5 Max, and about as long again for every further 4 seconds or so; **Export Video…** shows an estimate. It scales by **2×**, **4×** or **2.25×**; 2.25× is its route from 480p to 1080p (854×480 makes 1920×1088), and only Kandinsky can be set to it. Pick **Full** or **8-bit** weights (see [Getting Kandinsky VSR](#getting-kandinsky-vsr)). It runs on a Mac and needs a lot of memory: about 22 GB at 768×512 → 1536×1024 and an estimated 26 GB at 1280×720 → 2560×1440, so on a Mac with less memory the sheet offers only the scales that fit and says how large it can go. Rarely, a clip overflows its decoder; Atelier then decodes it again at full precision, which needs 31 GB or more, and on a Mac without that much the job stops and says so. On an iPad, choose a paired Mac that has it in **Run on** (see [On another device](#on-another-device)); with the iPad itself as the target, Kandinsky is shown but can't be picked. It upscales videos; for images, use Kandinsky ImageSR in **Upscale Image** ([Creating images](creating-images.md)).
- **SeedVR2** uses a SeedVR2 model from your models folder (download **SeedVR2 3B** or **SeedVR2 7B** in Models; pick which one under **SeedVR2 Model** when you have more than one). It restores the whole video in one diffusion step, many frames at once so detail stays steady, after enlarging it with bicubic resampling as it was trained on, and matches each frame's colors to the original's (the LAB color fix) so they don't shift. It makes videos up to 1920×1088, each side rounded down to a multiple of 16, and takes about 5 s a frame at 1920×1088 with the 7B model on an M5 Max. With **Run on** set to a paired device, it uses that device's SeedVR2 models.
- **H3** enlarges the video with MiniMax H3: its video VAE encodes the frames, a small network enlarges what it made, and an H3 video model then refines the picture in a light second pass. It works on any video, not only H3's own, of any length, and makes up to 3840×2160 (or as many pixels in another shape) at up to 4×. It stays close to the original: softer than Kandinsky, which draws in new detail, but much faster at 4K. From 960×544 to 4K on an M5 Max, a 22-frame clip takes under 3 minutes and a 5-second one (124 frames) about 22, using about 25 GB of memory. **Second Pass** is **Subtle** or **Off**; Off skips the refining, which is faster and softer and needs no H3 model. **H3 Model** picks the video model for the second pass: any MiniMax H3 video model in your models folder works, and the small distilled ones, such as HyperFlow, need the least memory. The second pass doesn't use LoRAs. Lettering and other details too small to make out in the original can come out wrong. The first time, click **Download H3 Upscaler** (see [Getting the H3 upscaler](#getting-the-h3-upscaler)). It runs on a Mac, and on the device itself: it can't be picked on an iPad or with a server in **Run on**. It upscales videos, not images.
- **Fast** uses Apple Super Resolution on the Neural Engine and takes seconds. macOS downloads its model the first time you use it. It offers only the scales your device supports (on some Macs, only 4×), for videos up to 1920×1080.

### Getting FlashVSR+

Atelier looks for FlashVSR+ in a **FlashVSR+** folder inside your models folder (Settings ▸ Models), and Quality is available for a version once all its files are there. **Download FlashVSR+** in the Upscale or Export Video sheet fetches whatever is missing, with its progress in the sheet; files already there are skipped, so an interrupted download picks up where it left off.

To download them yourself instead, for example on another machine, get these from [ruchangyao/FlashVSR_plus](https://huggingface.co/ruchangyao/FlashVSR_plus) on Hugging Face and lay them out like this:

```
Models/
  FlashVSR+/
    turbo/dit.safetensors        (Turbo, 5.7 GB)
    turbo/lq_proj_in.safetensors (Turbo, 1.2 GB)
    base/dit.safetensors         (Base, 5.7 GB)
    base/lq_proj_in.safetensors  (Base, 1.2 GB)
    TCDecoder.ckpt               (both, 189 MB)
    posi_prompt.pth              (both, 4 MB)
```

You only need the folder for the version you use (`turbo/` or `base/`), plus the two files both share. `posi_prompt.pth` is in [deAPI-ai/flashvsr-v1-1](https://huggingface.co/deAPI-ai/flashvsr-v1-1). Keep the file names as they are; Atelier reads them in place, without converting them.

FlashVSR+ is by OpenImagingLab, and Atelier's version follows T-Go LLC's vpipe port; both are Apache-2.0 (see **Settings ▸ About**).

### Getting ReCaVSR

Atelier looks for ReCaVSR in a **ReCaVSR** folder inside your models folder. **Full** is available once its three files are there at full size; **8-bit** needs only the 8-bit copy and the two small files (`prompt.safetensors` and `flashdecoder.safetensors`, 233 MB together), not the 10.6 GB transformer. **Download ReCaVSR** in the Upscale or Export Video sheet fetches whatever is missing, skipping files already there, the two small files first. To download them yourself, get these from [kopper/ReCaVSR](https://huggingface.co/kopper/ReCaVSR) (the VAE it also lists isn't needed):

```
Models/
  ReCaVSR/
    transformer.safetensors   (10.6 GB)
    prompt.safetensors        (4 MB)
    flashdecoder.safetensors  (229 MB)
    transformer_i8x.ckpt      (5.7 GB, written by Make 8-bit Copy or imported)
```

If you already have an 8-bit copy that Atelier made (on another Mac, say), click **Import 8-bit Copy…** in the same sheets and pick it, whatever it's named. Atelier checks that it's one of its own 8-bit copies and complete, then copies it into the ReCaVSR folder; your file stays where it is. It also brings the two small files: the ones beside the file you picked if they're there, otherwise it downloads them (233 MB). After that, choose **8-bit** under **Weights**: it works without downloading the full transformer, and Full still needs **Download ReCaVSR**. The button is off once the folder has an 8-bit copy. Other 8-bit formats of ReCaVSR aren't converted.

If you put `transformer_i8x.ckpt` in the folder yourself and the two small files aren't there, click **Download ReCaVSR**: it gets them first, 8-bit works as soon as they've arrived, and you can cancel the rest of the download if you only want 8-bit.

ReCaVSR is by Xijun Wang and others at the University of Science and Technology of China, Apache-2.0 (see **Settings ▸ About**).

### Getting Kandinsky VSR

Atelier looks for Kandinsky VSR in a **Kandinsky-VSR-2.0** folder inside your models folder, laid out as its Hugging Face page publishes it. With **Kandinsky** chosen in the Upscale or Export Video sheet:

- **Full** reads the published files: click **Download Kandinsky VSR** (17.5 GB from [Kandinsky-6.0-VSR-2.0-distilled2steps-Diffusers](https://huggingface.co/kandinskylab/Kandinsky-6.0-VSR-2.0-distilled2steps-Diffusers), at a fixed version), with its progress in the sheet. Files already there are skipped, but Cancel stops the file it's on, and that file starts again from the beginning next time; the three large ones are 3.2, 7.0 and 7.3 GB.
- **8-bit** reads an 8-bit copy of all three networks (9.9 GB) and the small config files, and nothing else. With **8-bit** chosen, **Download Kandinsky VSR** fetches the published files and then makes the copy; if they're already there, click **Make 8-bit Copy**, which writes it beside them (about 20 seconds from a fast internal drive, longer from an external one; **Stop** keeps what's written, and the next copy carries on). Once the copy is made you can delete the three large published files (`transformer/`, `vae/` and `latent_upscaler/diffusion_pytorch_model.safetensors`) if you only use 8-bit; Full then needs them downloaded again. 8-bit looks nearly the same as Full and runs at the same speed; it saves disk space and a little memory.

```
Models/
  Kandinsky-VSR-2.0/
    model_index.json, scheduler/, and a config.json in each folder below (5 KB together)
    transformer/diffusion_pytorch_model.safetensors     (3.2 GB)
    vae/diffusion_pytorch_model.safetensors             (7.0 GB)
    latent_upscaler/diffusion_pytorch_model.safetensors (7.3 GB)
    kandinsky_vsr_i8x.ckpt                              (9.9 GB, written by Make 8-bit Copy)
```

The Draw Things project format keeps sizes in steps of 64 pixels, so a result whose size isn't a multiple of 64 (a 2.25× upscale to 864×576, say) has its exact size kept beside it, and History, later upscales and timelines use that. Videos made at such a size by Atelier versions before Kandinsky VSR are listed a little smaller (832×576), and Upscale… and new timelines start from that listed size for them.

Kandinsky 6.0 VSR 2.0, its KVAE video autoencoder and its latent upscalers are by Kandinsky Lab, MIT (see **Settings ▸ About**).

### Getting the H3 upscaler

With **H3** chosen in the Upscale or Export Video sheet, **Download H3 Upscaler** fetches the network that enlarges the video (364 MB from [LBH-123-AI/Minimax_h3_latent_Upscaler](https://huggingface.co/LBH-123-AI/Minimax_h3_latent_Upscaler), at a fixed version), converts it, and keeps it in a **MiniMax-H3-Upscaler** folder in your models folder. It also fetches MiniMax H3's video VAE when you don't have it; an H3 video model downloaded in Models brings that along. For the second pass you also need an H3 video model with its text encoder.

The upscaler is by LBH-123-AI, Apache-2.0 (see **Settings ▸ About**).

### When it runs

The upscale runs in the Queue like any other job. The result is a new video after the original, with the same prompt and settings at the new size, and the soundtrack kept.

**Upscale…** makes a new video in History. To save a larger copy as a file instead, use **Export Video…** with an upscale (below).

## Exporting videos

**Export Video…**, on a video in History (its menu or the detail panel) and in the Video Editor, opens one sheet:

- **Upscale**: **None** (as it is), **Quality**, **ReCaVSR**, **Kandinsky**, **SeedVR2**, **H3** or **Fast**, as above, with Quality's **Turbo** or **Base**, ReCaVSR's or Kandinsky's **Full** or **8-bit**, SeedVR2's model, and H3's **Second Pass** and model.
- **Scale**: the scales that work for the video (disabled with None). The sheet shows the size it makes and, when upscaling, about how long it takes.

Then you choose where to save it. As it is, it exports right away. Upscaled, it's a job in the [Queue](queue.md#exports): it waits its turn after what's already queued, shows its progress in the status bar and the Queue, and writes the file when it's done. The video in History (or the timeline) is left as it is.

To upscale a video from outside Atelier, [bring it in](#videos-from-outside) (drop it on the Create canvas) and choose **Export Video…** on it in History. HDR video comes out as SDR.

## On another device

Videos, upscales and exports can run on a [paired server](remote.md), chosen with **Run on** in the inspector. A video sends its reference images, reference video (its frames, as prepared here) and audio file, and, on a server whose Atelier lists the "ref2va-references" feature, a reference video's own sound and the moodboard's clips and audio files (see [Remote generation](remote.md); with an older server, turn off **Use Clip's Sound** and take them off the moodboard, or run on this device) and brings back every frame, the soundtrack and the frame rate, and is saved like one made here. **Upscale…** uses the server's FlashVSR+, ReCaVSR, Kandinsky VSR or Apple Super Resolution rather than this device's: a clip made on that server doesn't need its frames sent back while the server still has them, for up to 7 days. **Export Video…** with an upscale sends the frames there and encodes the file on this device. Upscales and exports aren't picked up again after a quit.

## Files

Videos are saved as MP4, with AAC sound when there is any. **Settings ▸ Images ▸ Video Format** picks **H.264** (plays everywhere, the default) or **HEVC** (smaller files). With **Save Generated Images to Output Folder** on, each new video is also written there. With **Include Generation Settings in Saved Images** on, the MP4 carries its prompt, model, seed and settings, as images do.

## On iPad

Everything above works on iPad; touch and hold a video for its menu. Scrubbing a History tile needs a pointer, so on iPad play the video in the detail panel instead. Fast upscaling takes videos up to 1440×1080 on iPad. iPadOS stops generation in the background, so a video that was being made when you switched away may fail; **Retry** in the Queue runs it again.
