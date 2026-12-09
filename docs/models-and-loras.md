# Models and LoRAs

Atelier keeps models and LoRAs in your models folder (see [Settings](settings.md)), in the same layout as Draw Things, so the two apps can share one folder. It can also read models and LoRAs from [additional folders](settings.md#additional-model-folders), such as an external drive.

## Models

Click **Models** in the sidebar.

- **Show**: Downloaded, Available or All. The catalog is the Draw Things community list plus models you imported.
- **Refresh** reloads the catalog, rescans the models folder, and rereads the model lists (Atelier's `atelier-models.json` and Draw Things' `custom.json` and `custom_lora.json`), so changes you make to them in a text editor show up without restarting Atelier. It also downloads the community list from models.drawthings.ai (hosted on GitHub, so a firewall may show it as github.com). Otherwise Atelier checks for a new list at most every 12 hours, whether the last try worked or not, and uses the last list it downloaded in between. If it has none, for example with no network, it uses the copy it shipped with, which may not have the newest models.
- Select a model to see its file, family, size on disk and description, and a link to its Hugging Face page when it has one.

### Selecting several

⌘-click adds a model to the selection, ⇧-click selects a range, and ⌘A selects every model the list shows. **On iPad**, tap **Select** in the toolbar, tap the models, then **Done** (with a keyboard or trackpad, ⌘- and ⇧-click work too); the selection stays after Done.

With several selected, the inspector shows how many, their size on disk (not counting shared text encoders and VAEs), how many are downloaded, their folders and family, and the commands that work on all of them: **Reveal in Finder**, **Move To**, **Move to Trash**, **Download** and **Cancel Download**. The context menu has the same commands. Each works on the selected models it fits and is unavailable when it fits none: **Download** downloads the ones not downloaded yet, to the folder in **Add To**, **Move to Trash** skips a model that's downloading or used by a queued job, and the confirmation says which. Commands for one model, such as **Make 8-bit Copy** and the Hugging Face page, are in its own inspector. A search or **Show** filter that hides a selected model also takes it out of the selection, so a command never reaches a model you can't see. **On iPad**, **Show in Files** opens one folder, so it works when all the selected files are in the same one.

### Downloading

Select a model and click **Download**. Atelier also downloads the text encoders and other files the model needs. Progress shows in the list; **Cancel Download** stops it, and downloading again later resumes where it stopped.

**On iPad**, tap **Download** in the list, or touch and hold a model. Keep Atelier open until a large download finishes: in the background iPadOS may pause it. Models are saved in your models folder, by default **On My iPad ▸ Atelier ▸ Models**. You can also copy model files there from a Mac with the Files app. Large models can run on an iPad with less memory than their size: the engine loads weights as it needs them, so it may just be slower.

### Deleting

**Move to Trash** moves the model's file to the Trash. Text encoders and other files that other models share are kept. For an imported model, its entry is removed from the library too. If an imported model's file has gone missing from the folder, it says "File missing" and **Remove from Library** cleans up the entry.

With several models selected, **Move to Trash** (or the Delete key on the Mac) asks once for all of them, saying how much goes and which imported ones lose their entry in Atelier's model list. A model listed only in Draw Things' list loses just its file: Draw Things' list is left as it is, and the entry stops showing with the file. A VAE an import wrote for itself goes when nothing outside the selection uses it, so trashing an imported model together with its 8-bit copy takes their VAE too. If a file can't be moved to the Trash, the rest still go and Atelier says which stayed.

### Choosing where new models go

With [additional model folders](settings.md#additional-model-folders), **Add To** at the bottom of the Models screen picks the folder that downloads, imported checkpoints and LoRAs, and 8-bit copies go to, so a model can land on the internal drive without moving it afterwards. The import sheets show the same choice. The free space beside it is for that folder's drive. With one models folder, **Add To** is there but can't be changed. If the chosen folder can't be reached, for example on a disconnected drive, new files go to the first models folder that can be, and a note beside **Add To** says so (“Models isn't connected; adding to Atelier”). They go back to the chosen folder once it's reachable again.

- A download puts the model's text encoders, VAE and other files there too, except ones a models folder already has.
- An import is converted straight into that folder, and its entry goes in that folder's `atelier-models.json`, Atelier's own list of the models and LoRAs whose files are there.

### Moving between folders

With [additional model folders](settings.md#additional-model-folders), the **Folder** column shows which folder each model's file is in. To choose what lives on the internal drive and what on an external one, select a model and pick a folder from **Move To** (also in the list's context menu), then confirm.

- The model's text encoders, VAE and other files it needs move with it. A file that another model outside the destination also needs is copied instead, so that model keeps working when the other drive isn't connected. A file the destination already has stays where it is.
- An imported model's entry in Atelier's list moves to the destination folder's `atelier-models.json`. Draw Things' lists aren't changed: they name files wherever they are.
- Between two drives, every file is copied, read back and compared before the originals are deleted. Keep both drives connected until it finishes. Cancelling (the × beside the progress) before the copies are done leaves everything where it was. On one drive the files are just renamed, which is instant.
- A move waits for a generation in progress to finish, and generations started meanwhile wait for the move. **Move To** is unavailable while a download, import or 8-bit copy is running, while a queued job uses the model, or when there's only one models folder.
- With several models selected, **Move To** moves them all in one go, after one confirmation. A file two of them need moves once (or is copied once, if a model you didn't select needs it too). A selected model already in the destination is skipped, and the confirmation names it. The progress shows which one is moving ("Moving 2 of 5"). Cancelling leaves the one being copied where it was and starts no more; the ones already moved stay moved.

### Importing a checkpoint

To use a model that isn't in the catalog, such as a fine-tune you downloaded:

1. Click **Import…** in the Models toolbar, choose **Choose Files…** and pick one or more `.safetensors` or `.ckpt` files, or drop them on the Models list. To download one first, choose **From Hugging Face Link…** instead (see [Importing from a Hugging Face link](#importing-from-a-hugging-face-link)).
2. Atelier inspects each file and shows the model family it detected. Give it a name if you like, or remove a file you don't want to import.
   For a MiniMax H3 video checkpoint, a **Model** menu also says whether it's FL2VA (first and last frame) or Ref2VA (reference images). HyperFlow H3 Flash files are told apart by their weights; for other H3 files the two look the same, so the menu goes by the file name, and if the name doesn't say, you pick one before the file can be imported.
3. Start the import. Converting a checkpoint takes a few minutes and a lot of memory; a 10 GB file can take 10 to 30 minutes.

On iPad, Import… opens the Files picker. Importing a checkpoint and Make 8-bit Copy work there too but haven't been tried on an iPad yet; converting needs a lot of memory, so a Mac is the safer place for large checkpoints.

The converted model is saved in the folder chosen in **Add To** as `<name>_f16.ckpt`, marked **Imported**, and any text encoders or VAE it needs are downloaded. It then appears in Create's model menu.

### Importing a VAE

A model can decode with another VAE of its family, picked in its [VAE](creating-images.md#vae) setting. To add one, import the VAE file as you would a checkpoint: **Import… ▸ Choose Files…**, a drop on the Models list, or **From Hugging Face Link…**.

- A VAE already in Draw Things' format (a `.ckpt` file) is copied, with its `-tensordata` file if it has one (on iPad, pick both files together). Atelier compares its tensors with the VAE of every model family whose own VAE is in a models folder and shows the family it fits (**Detected: VAE for FLUX.1, HiDream I1 and Z-Image**). Where two families share a VAE layout but not a latent space (Stable Diffusion 1/2 and SDXL, SD3 and FLUX.1), the tensors can't tell which it was made for, so a **Family** menu asks, even when only one of them has its own VAE in a models folder, and the file can't be imported until you pick one. FLUX.2 and Ideogram 4 decode with the same VAE file, so they're one family here: a VAE imported for it is offered to both, with no menu to choose.
- VAEs in their original or ComfyUI layout, from `.safetensors` or a PyTorch `.ckpt`/`.pt`, are converted on this device, and so are Stable Diffusion 1/2, SDXL, FLUX.1, FLUX.2 and Qwen Image 2.1 VAEs in the diffusers layout (a `vae/diffusion_pytorch_model.safetensors`). The import sheet reads the file first and shows the family it's for before anything is converted:
  - Stable Diffusion 1/2 and SDXL (also SVD, PixArt and AuraFlow), such as `sdxl_vae.safetensors` with its fp16 fix or `vae-ft-mse-840000-ema-pruned`.
  - SD3 and FLUX.1 (also HiDream I1 and Z-Image), such as FLUX.1's `ae.safetensors`.
  - FLUX.2 (also Fibo 2.0, MOSS Image, ERNIE Image and Ideogram 4). The engine doesn't read a VAE's latent statistics from the file, so a FLUX.2 VAE whose statistics differ from FLUX.2's own is refused.
  - Wan 2.1, Qwen Image, Krea 2, Cosmos and LongCat, such as [madebyollin's texture fix](https://huggingface.co/madebyollin/texture-fix-vae-for-qwen-image-1-and-krea-2); Qwen Image Layered's, with its alpha channel, only for Qwen Image Layered.
  - Qwen Image 2.1, such as ComfyUI's `qwen_image_2.1_vae_bf16.safetensors` or [madebyollin's texture fix for it](https://huggingface.co/madebyollin/texture-fix-vae-for-qwen-image-2.1). Its VAE is a network of its own, so a Wan 2.1 or Qwen Image VAE never fits it, nor it them.
  - Wan 2.2, Hunyuan Video, LTX-2 and LTX-2.3. An LTX-2 VAE file holds only the video VAE: its audio decoder and vocoder come from the model's own VAE.
  - Stable Cascade's stage A.
  - MiniMax H3 Image, in ComfyUI's layout (`ostris_h3_image_vae_fp16.safetensors` from [ostris/ostris_h3_image_vae](https://huggingface.co/ostris/ostris_h3_image_vae)) or in diffusers' (that repo's `diffusion_pytorch_model.safetensors`).
  - MiniMax H3 (video), in ComfyUI's layout: a video VAE such as `minimax_h3_video_vae_mt_fp16.safetensors` from [lovartai/H3-VAE-MT](https://huggingface.co/lovartai/H3-VAE-MT), or an audio VAE such as that repo's `minimax_h3_audio_vae_mt_fp32.safetensors`. A video VAE in diffusers' names is read too, with its encoder or as a decoder alone (FastVideo's `quality-36L/decoder.safetensors`); a video decoder without its encoder becomes a decoder-only VAE. MiniMax H3's VAE file holds the video and the audio VAE together, so the part the file doesn't have comes from the model's own VAE: a video VAE keeps the model's sound, an audio VAE the model's pictures, and a decoder-only video VAE leaves encoding pictures and sound to the model's own VAE. A VAE trained with latent statistics other than MiniMax H3's (`latents_mean`, `latents_std`) is refused, as are decoders the engine can't run: distilled or Sol decoders with fewer layers, X2 decoders that decode at twice the size, single-frame ("T1") decoders trained to decode one frame at a time, and int8 or NVFP4 copies. The audio VAE in diffusers' layout is refused too: use ComfyUI's file.

  Wan 2.1, Wan 2.2, Qwen Image and LTX-2 copies in the diffusers layout (a `vae/diffusion_pytorch_model.safetensors`), and Wan VAEs cut down to 2D, are refused: use the original or ComfyUI file instead. Other VAEs (SeedVR2, Kandinsky) can only be imported already in Draw Things' format. A VAE without an encoder becomes a decoder-only VAE. A file whose tensors don't fit the family's VAE is refused naming the tensor. From a Hugging Face link, the family or the reason is usually said before downloading, when the file's header can be read from Hugging Face; otherwise the import sheet says so after the download.
- A VAE is only imported once a model of its family has its own VAE in a models folder: that's what it's converted and checked against. It must have that VAE's decoder, tensor for tensor, and either the same encoder or none (then it only decodes, and images still go in through the model's own encoder).
- The name you give it is what the VAE setting shows; leave it empty to use the file name. The file goes in the folder chosen in **Add To** as `<name>-vae_f16.ckpt`, numbered if that's taken (`<name>-2-vae_f16.ckpt`), and is listed in that folder's Atelier model list (`atelier-models.json`) with its name and family. It never takes the name of a VAE a model uses as its own, so a model's own VAE is never replaced.

**Import… ▸ VAEs…** lists the VAEs in your models folders: the ones you imported, the ones models use as their own (with the downloaded models that use each), and other VAE files found there, with the families each fits. From a VAE's menu (or by right-clicking it), **Rename…** changes the name an imported VAE shows in the VAE setting, **Show in Finder** (Mac) shows its file, and **Move to Trash…** moves its file to the Trash and drops it from Atelier's list. A VAE a downloaded model uses as its own can't go to the Trash; delete the model instead. Nor can any model's own VAE while one of your models folders isn't connected, since a model there may use it. A setting that still picks a trashed VAE shows it as missing.

### Importing from a Hugging Face link

Atelier can download a model or LoRA from Hugging Face and import it in one go. Choose **Import… ▸ From Hugging Face Link…** on the Models or LoRAs screen, or drop a link from your browser on either list.

1. Paste the link and click **Look Up**. A full `https://huggingface.co/…`, `https://hf.co/…` or `hf://…` link already on the clipboard is filled in and looked up. Any link into a model repo works: the repo's page, a folder (`/tree/main/transformer`), a file's page (`/blob/…`), its download link (`/resolve/…`), `hf://owner/repo` or just `owner/repo`. Datasets, Spaces and other sites can't be imported.
2. Pick what to import. Each checkpoint file in the repo is a row. A model split into parts (`model-00001-of-00003.safetensors` and so on, with its `.index.json`) is one row; the parts are joined into one file after downloading. A Diffusers repo (one with a `model_index.json`) gets a first row for its `transformer/` or `unet/` folder, with a **Precision** menu (fp16 is picked when there is one, then bf16, then the default files; `.safetensors` before `.bin`). Its `text_encoder/` and `vae/` aren't imported, since Atelier downloads its own converted text encoders and VAE for the family. Two exceptions: the MiniMax H3 Image VAE, and Fibo 2.0's text encoder, which is downloaded with the transformer and converted along with it. A file that can't be imported is still listed, with the reason.
3. Check **Import as**: **Model** or **LoRA**. It starts on the screen's kind, and on LoRA for a repo or file that looks like one.
4. For a model, Atelier reads the file's header from Hugging Face and shows the family it detected (**Detected: FLUX.1**) before anything is downloaded. If it can't tell from the header, it says so but still lets you download; the import sheet checks the downloaded file. The size shown beside **Add To** is what the download and the import need: about twice the file for a model, plus the text encoders and VAE still to download, and a little more than the file for a LoRA.
5. If the catalog already has the repo's model converted, **Download Converted** fetches that instead, with its text encoders and VAE.
6. Click **Download**. Files download one at a time and are checked against Hugging Face's checksums. You can close the sheet with **Continue in Background**; progress shows at the bottom of the Models screen (and of the LoRAs screen for a LoRA). When the download is done, the usual import sheet opens with the file: name it and import as above. Once everything from a download has imported, its downloaded files are deleted. If you remove a file from the import sheet, cancel it, or its import fails, the download stays under **Unfinished Downloads**.

Downloads go into a hidden `.huggingface` folder inside the folder chosen in **Add To**, so nothing is copied between drives. A download that's cancelled, fails or is interrupted by quitting keeps what it has: the sheet's **Unfinished Downloads** lists it with the space it uses, and **Resume** carries on where it stopped (**Import** opens the import sheet again for one that finished downloading but wasn't imported). **Discard** deletes it. Nothing there is deleted on its own.

**Gated and private repos** (FLUX.1 [dev], for example) need a [Hugging Face token](settings.md#hugging-face) and, for gated ones, the model's terms accepted on its Hugging Face page while signed in as the token's account. Atelier says which is missing. Public repos need no token.

A model that needs a text encoder or VAE that no models folder has and the download server doesn't carry isn't imported: the import sheet says what's missing, and nothing is added to the model list.

**MOSS Image fine-tunes** are converted by a dedicated importer and work like the official MOSS Image model. It takes OpenMOSS' layout (for example Kromoss) and checkpoints saved by ComfyUI, including ComfyUI's INT8 (ConvRot) and FP8 checkpoints. Their weights are expanded to full precision, so the imported model is full size; make an 8-bit copy afterwards to shrink it. To edit images with MOSS Image, add a [MOSS Image Edit LoRA](#moss-image-edit-loras).

Some families can't be imported yet: HiDream O1, Qwen Image 2.1, LTX-2, SeedVR2, Kandinsky and Würstchen. Atelier tells you after inspecting the file. LongCat-Video Avatar imports from a single `.safetensors` file of its DiT with any distillation LoRA already merged in (the engine can't apply LongCat LoRAs); Meituan's sharded `base_model` folder and its distillation LoRAs have to be merged into one file first: `Scripts/longcat-avatar-merge.py` writes one merged file per LoRA.

### Fibo 2.0 Edit Turbo

[Fibo 2.0 Edit Turbo](https://huggingface.co/briaai/Fibo-2.0-edit-turbo) from Bria edits an image from an instruction ("make the sky purple", "give the fox a scarf") and also makes images from a prompt alone. It isn't in the catalog, so it has to be converted first:

- Its license is **CC BY-NC 4.0: non-commercial use only**. You accept it on Hugging Face before you can download the files.
- Install it with **Import… ▸ From Hugging Face Link…** and the link `briaai/Fibo-2.0-edit-turbo` (a [Hugging Face token](settings.md#hugging-face) is needed, since the repo is gated). Atelier downloads the two transformer files and joins them, downloads the Qwen3-VL text encoder from `text_encoder/` and converts it to `fibo_2_qwen_3_vl_4b_f16.ckpt`, then converts the model. All of it needs about 50 GB free while it runs and about 25 GB afterwards. It uses FLUX.2's VAE, which is downloaded if missing.
- To import files you downloaded yourself, join the two transformer files into one `.safetensors` and keep the repo's `text_encoder` folder beside it (or beside its folder, as in the repo's layout); the import converts the text encoder first. Without it, the import sheet says so and won't import the model.
- Use **Edit** with the image on the canvas; moodboard images are sent as further images to edit. A prompt that is a JSON object with an `edit_instruction` key is passed as it is.
- It runs at 4 steps with Euler A Trailing and resolution-dependent shift, at 1024×1024 by default. It's distilled without CFG, so there's no Guidance setting and the negative prompt is ignored. LoRAs aren't supported.

### Ideogram 4.6 dev

[Ideogram 4.6 dev](https://huggingface.co/ideogram-ai/Ideogram-4.6-dev) is Ideogram 4 distilled to make an image in 12 steps. It isn't in the catalog, so it has to be imported:

- Its license is the **Ideogram 4.6 Non-Commercial License**: in short, use for non-commercial purposes or by a business with under US$1 million in yearly revenue, and no hosting the model or its converted files for others. It also says what you may do with the images you make. Read it on Hugging Face, where you accept it before you can download the files.
- Install it with **Import… ▸ From Hugging Face Link…**. Ideogram's repos are gated, so add a [Hugging Face token](settings.md#hugging-face) first, signed in as the account that accepted the license.
  - The route Atelier is tested with is the single ComfyUI file, about 19 GB: `https://huggingface.co/ideogram-ai/Ideogram-4.6-dev-Comfy/blob/main/diffusion_models/ideogram_4.6_bf16.safetensors`. A link to the file picks its row in the sheet. With the repo's link, pick `diffusion_models/ideogram_4.6_bf16.safetensors` yourself: the sheet also lists `ideogram_4.6_int8_convrot.safetensors`, which can't be imported yet, and two text encoders and a Magic Prompt LoRA, which Atelier doesn't need. The model's file is named after it, `ideogram_4.6_bf16_f16.ckpt`.
  - The Diffusers repo, `ideogram-ai/Ideogram-4.6-dev`, should work too, since its transformer has the same weights under names the importer also reads, but it hasn't been tried. Its **Diffusers model** row downloads the `transformer/` parts and joins them; its text encoder and VAE aren't downloaded.
- It uses Ideogram 4's Qwen3-VL 8B text encoder and FLUX.2's VAE, which download after the import if no models folder has them.
- It runs at 12 steps with DDIM Trailing and Shift 1 at 1024×1024 by default, on its own schedule, which follows the image size by itself, so Resolution-Dependent Shift is shown disabled. With another sampler, or a [Scheduler](creating-images.md#scheduler) other than Sampler's Own, it runs on the usual flow schedule as Ideogram 4.0 does, which it wasn't distilled for, and Resolution-Dependent Shift applies again. It's distilled without CFG, so there's no Guidance setting and the negative prompt is ignored. Prompts are written as for Ideogram 4, including its JSON prompts, layout prompts and **Expand Prompt to JSON**.
- To shrink it, use [Make 8-bit Copy](#make-8-bit-copy-moss-minimax-h3-longcat-and-ideogram-4-models), which offers 8-bit, 8-bit S, 8-bit SH and 6-bit SH copies.
- It's also an [edit model](creating-images.md#image-to-image): it takes up to several pictures as references and follows an instruction.
  - **Image numbering.** In Edit mode the canvas is image 1, and the [Moodboard](creating-images.md#moodboard)'s images with a weight above 0% follow as image 2, 3 and on, in board order. In Generate mode the moodboard's images start at image 1. Keep **Strength** at 100%: Ideogram's own pipeline always starts an edit from noise, with the pictures as references. Lower, the run also starts from the canvas, which the model wasn't made for.
  - **Size.** The result has the frame's size, and the canvas goes in at that size: to edit a picture at its own shape, use **Match Size to Image** first. Atelier doesn't resize the frame for you. Moodboard images go in at their own size, scaled down to fit 4096 × 4096 pixels and trimmed to multiples of 32 (the reference grid), with the same bicubic filter Ideogram's pipeline uses.
  - **Limits.** Every picture, and the result, must be 256 to 8,192 pixels a side, at most 4096 × 4096 pixels in all and no longer than 6:1; the result's sides must be multiples of 16. The pictures together may take at most 20,480 reference tokens, one per 32 × 32 pixels (a 1024 × 1024 canvas takes 1,024, a 4096 × 4096 one 16,384). A run outside these is refused before it's queued, with Generate disabled and the reason in the status bar; agents and servers refuse it the same way.
  - **Prompts.** An edit's prompt is Ideogram's instruction caption, a JSON object of its own: `{"instruction_caption": {"high_level_instruction": "…", "content_change_instructions": [{"type": "object_reference:object_modify", "desc": "…"}], "content_that_stay_the_same": [{"type": "background_reference", "desc": "…"}], "style_change_instructions": [], "style_that_stay_the_same": [{"type": "style_reference", "desc": "…"}]}}`. Each list holds typed entries (Ideogram's types, such as `object_add`, `object_remove`, `character_reference:character_modify`, `layout_reference` or `style_transfer`), and the text refers to the pictures as image 1, image 2 and so on. Write it minified, keys in that order. **Expand Prompt to JSON** is shown disabled for runs with references, since it writes the text-to-image form.
  - **Keep Unchanged Pixels** (Image to Image section, on by default) puts back, after the run, the pixels the edit didn't change from the canvas image, as Ideogram's pipeline does by default (its snapback): areas that differ from the canvas by less than a small threshold come back exactly as they were, and the changed areas blend into them over about 60 pixels, matched to the colour around them. It's used only when the run edits the canvas, so it's shown disabled otherwise, and not when the canvas has transparent areas or a mask, which decide what changes themselves. On a server, the server applies it.

### MiniMax H3 Image

[MiniMax H3 Image](https://huggingface.co/MiniMaxAI/MiniMax-H3-Image) makes images from a prompt and edits one or more pictures from an instruction, in one model. It isn't in the catalog, because it's converted on your Mac from Comfy-Org's files on Hugging Face. Atelier walks you through it:

- Its license is the **MiniMax-H3-Image Community License**, which doesn't cover use in the European Union, the United Kingdom, South Korea or the United States. Read it on Hugging Face before you download the files.
- In **Models**, show **Available** or **All**, find the **MiniMax H3 Image (8-bit SH, converted on this Mac)** row and click **Install…** (also in the row's detail and right-click menu). The row stays until an 8-bit SH copy is installed. The Models list also offers Draw Things' ready-made H3 Image downloads (8-bit, 6-bit, 8-bit S and 4-bit S), which need no conversion; 8-bit SH and 6-bit SH are only made by this install.
- At the top of the sheet, pick what to install under **Install**, whether to move the full-precision copy to the Trash afterwards, and the folder it goes to.
- **Download and Install** downloads `minimax_h3_image_pruned_bf16.safetensors` (40 GB) and, if you don't have it, `minimax_h3_image_vae_fp16.safetensors` (1.2 GB) from Hugging Face, checks each against its checksum, installs, then deletes the downloads. **Cancel** stops the download; clicking **Download and Install** again picks it up where it was, and meanwhile it's listed with the Models screen's unfinished downloads. With the download, the install needs about 105 GB of free space while it runs.
- Or download the two files in your browser with the links under **Or install from files you downloaded**, click **Choose Downloaded Files…**, pick both, and click **Install**. If you pick only the model, the VAE is taken from the same folder or from a `vae` folder beside it, as long as its name still starts with `minimax_h3_image_vae` or it's the only H3 Image VAE in that `vae` folder. Atelier imports the model, converts the VAE to `minimax_h3_image_vae_f16.ckpt`, and makes the copy you chose under **Install**: by default an 8-bit SH copy, 21 GB, which on a 48 GB Mac makes a 2048×2048 image in well under a minute where the full-precision file takes many minutes, and stores the weights rotated (Draw Things' form of ComfyUI's ConvRot) so it comes out the closest to the full-precision model; an [8-bit S copy](#make-8-bit-copy-moss-minimax-h3-longcat-and-ideogram-4-models), the same size and speed and the format of Draw Things' own files, but further off (on a test image it drew a shape the full-precision model didn't, and its pixels and perceptual distance were about twice as far off as 8-bit SH's); a 6-bit SH copy, about 17 GB, rotated the same way, close behind 8-bit SH at the same speed; or a 4-bit S copy, about 12 GB, for Macs with less memory, at some cost in detail. 8-bit SH and 6-bit SH are Atelier's own formats, which Draw Things can't read. With Atelier 0.25, an 8-bit SH or 6-bit SH copy broke when JIT Weights Loading (Settings ▸ Performance) rewrote it, which happens when that's set to Always or, on Macs with less memory, Automatic; from then on Atelier crashed whenever it loaded the model. Atelier now repairs such copies in place, in moments and without downloading anything again: at launch it looks through the models folders in the background (after the first launch, only files that are new or changed), and again after an import, a new copy or an added folder; a model it hasn't looked at yet is checked just before it loads. An 8-bit SH copy is rewritten a second time the next time it loads, and one that was lost some of its weights for good: Atelier says it's damaged when you generate with it instead of crashing, and you need to delete it in Models and install it again. A copy on a drive Atelier can't write to can't be repaired until the drive or file is writable. The SH copies take a few minutes to write, the 4-bit S copy a few hours. The text encoder is MiniMax H3's and downloads afterwards in the Models list.
- **Move the full-precision copy to the Trash afterwards** is on by default. It moves only the converted `.ckpt` Atelier wrote, never the `.safetensors` files you downloaded, which you can delete yourself once it's installed.
- The install needs about 90 GB of free space while it runs and about 50 GB afterwards (about 45 GB with 6-bit SH, 40 GB with 4-bit S). If it stops part way, run it again: finished steps are skipped.
- To have more than one copy, say 8-bit S and 6-bit SH to compare, select the installed model and click **Install Another Copy…** in its detail. The sheet marks the formats you already have; pick another and click **Download and Install**, or choose the model file again if you still have it (the VAE isn't needed this time). The new copy is installed beside the old one, sharing the VAE and text encoder, and both appear in the model picker.
- To do it by hand, import the model file with **Import…** (or drop it on the Models list), then import the VAE file the same way, then use **Make 8-bit Copy**.
- Every H3 Image model uses one VAE, `minimax_h3_image_vae_f16.ckpt`. An H3 Image VAE file imported on its own while no models folder has that file becomes it. Once one has it, another H3 Image VAE (MiniMax's again, or another one, such as ostris's) is imported as an alternative VAE to pick in the VAE setting (see [Importing a VAE](#importing-a-vae)), and the one you have is left as it is. A VAE in a models folder on a drive that isn't connected doesn't count, so importing one while that drive is unplugged installs another copy of the model's own.
- For an edit, use **Edit** with the picture on the canvas; moodboard images are sent as further pictures. The prompt calls them `<Picture 1>` (the canvas), `<Picture 2>` and so on.
- It runs at 6 steps with DDIM Trailing and Shift 1, the schedule it was distilled for, at 2048×2048 by default; it works from about 4 to 20 megapixels and is at its best around 16 (4096×4096). For this model the size popover offers up to 48 megapixels and sides up to 11264 px, and you can type any size in steps of 64, such as 5120×3840 or 4480×4480. With the 8-bit S copy on a 48 GB Mac, 16 megapixels takes under two minutes and about 26 GB of memory. It's distilled without CFG, so there's no Guidance setting and the negative prompt is ignored. You can pick any sampler, scheduler and step count: DDIM Trailing and LCM run the model's own schedule, at 1, 2, 3 or 6 steps its trained grid, at other step counts that grid's curve stretched to the steps. Other samplers run as on other flow models, which the model wasn't distilled for; a [Scheduler](creating-images.md#scheduler) other than Sampler's Own spaces their steps along the trained grid's curve, as ComfyUI does. Shift works on this model as on other flow models: 1 is the schedule it was distilled for, and a higher Shift spends more of the steps at high noise (with an input image, a low Strength then runs fewer of them). ComfyUI ignores Shift for this model, so results at any Shift but 1 differ from ComfyUI's. Resolution-dependent shift doesn't apply to it, so the inspector shows that disabled.
- **Empty Picture Steps** (in Sampling, off by default): for its first steps of text to image, the model also sees an empty black picture, as it does when it edits, and then finishes on the prompt alone. This softens its hard text-to-image rendering: skin, stubble, crowds and printed type come out more natural, without the over-sharpened, crunchy look. The composition comes out differently from a run without it, since the first steps lay it out. It costs about 10 seconds per image (the prompt is encoded twice). It isn't used with a picture on the canvas or in the moodboard, where the model is editing already. 2 is KJNodes' setting and a good place to start; 0 turns it off. It's saved with each step; Use Settings on an older step turns it off, to make that step again. A Compute server needs an Atelier that has it. This is the "text with empty image" mode of KJNodes' MiniMax H3 Prompt Weight node in [ComfyUI-KJNodes](https://github.com/kijai/ComfyUI-KJNodes).
- **Sol Attention** (its own section, off by default) switches the model to sparse attention from **Start Step** on, as for [MiniMax H3 video](video.md). It pays off on large images, where attention is a large part of each step: at 4096×4096 on an M5 Max, Tau 1 from step 2 cut sampling by about 18% (about 24% from step 1), with a clean image that differs in small details from one without it. Below about 4 megapixels it saves little (around 3% at 1024×1024). **Tau** 1 is this model's default; 0.5 saves about half as much, and 2 or more breaks the image into blocks. Starting at step 1 saves more and moves the composition a little more. It's saved with each step, and a Compute server needs an Atelier that has it.
- It expects a long, detailed English description of the whole image, so a short prompt gives a plainer picture than the examples online.
- When you edit a picture this model made, use a different seed from the one that made it. With the same seed the model reproduces the picture with harsher contrast and barely applies the edit.

### Model files Atelier can't match

Atelier only lists a model it can find in a catalog or a model list (`atelier-models.json`, or Draw Things' `custom.json`), because the file alone doesn't say which family it is. [Import from Draw Things](getting-started.md#import-from-draw-things) lists the other files in a folder, each with one of these reasons:

- **Not converted yet.** The file is an original checkpoint or LoRA, which the engine can't run as it is. **Import as Model…** or **Import as LoRA…** converts a copy, and with two or more such files, buttons above the list import them all at once.
- **Converted, but not registered.** Draw Things converted the file, but no `custom.json` in the chosen folders lists it. Draw Things usually keeps that list in its Documents folder, even for files on another drive, so add that folder first. If the file still isn't explained, choose its **Model Family**, or use **Set To** above the list to give many files the same family. For a MiniMax H3 LoRA that works with both H3 Image and H3 video, choose **MiniMax H3 Image and Video** (see [Importing a LoRA](#importing-a-lora)). When you click **Import**, Atelier adds it to the `atelier-models.json` in the file's folder, taking its encoders and default settings from a catalog model of that family.

The file itself doesn't say what it is, so Atelier can't check your choice. If it's wrong, the model won't load or will produce noise. To change it, edit the file's entry in that `atelier-models.json` (its entries are written the way Draw Things writes `custom.json`'s); don't use **Move to Trash**, which also trashes the model file.

If the community catalog couldn't be reached, the list says so, because it may then include models newer than the copy Atelier shipped with.

### Make 8-bit Copy (MOSS, MiniMax H3, LongCat and Ideogram 4 models)

An imported MOSS, MiniMax H3 (such as HyperFlow H3 Flash), LongCat-Video Avatar or Ideogram 4 (4.0 or 4.6 dev) model is full precision and large. Atelier can write a smaller copy at about half the size. Select the model and click:

- **Make 8-bit Copy**: like Draw Things' "8-bit" models. Slow to write.
- **Make 8-bit S Copy**: like Draw Things' "8-bit S" models. These can run on the Apple Neural Engine (see Performance in [Settings](settings.md)).
- **Make 8-bit SH Copy** and **Make 6-bit SH Copy** (Ideogram 4 only): the weights are stored rotated, as in MiniMax H3 Image's install, which keeps them closer to full precision than 8-bit S at the same size (8-bit SH) or about 40% of the full size (6-bit SH). These are Atelier's own formats, which Draw Things can't read.

MiniMax H3 and LongCat models only offer **Make 8-bit S Copy**, the format Draw Things' own files of them use. The copy is faster too: each step reads half as much from memory, and it leaves more room for the text encoder.

A model made by [Merge LoRAs into a Model](#merge-loras-into-a-model) from one of these families gets the same buttons, and a merged MiniMax H3 Image also offers **Make 8-bit SH Copy**, the format its install makes by default. The copy keeps the merged model's **Merged From** recipe.

The copy is saved in the folder chosen in **Add To** and listed as "<name> (8-bit)", "<name> (8-bit S)", "<name> (8-bit SH)" or "<name> (6-bit SH)" with the same settings. Pick it in Create like any other model. Once a copy exists, its button goes away. You can keep the full-precision model or move it to the Trash.

While it's being written the copy has a `.partial` name, so it isn't listed or picked before it's finished. If it stops part way (a quit, a full drive), make it again: it picks up where it was. If a tensor of the full-precision model can't be read, the copy stops with an error and isn't listed.

### Merge LoRAs into a Model

**Merge LoRAs…** (in the model's details, or its right-click menu) writes a new model with one or more LoRAs built into its weights, at the weights you choose. The new model runs without the LoRAs, so you don't need to add them each time, and it doesn't pay their cost at every step. The model and the LoRAs stay as they are.

Merging works only on full-precision models (FP16, BF16 or FP32 weights, also when the file stores them compressed). For an 8-bit or other quantized model, **Merge LoRAs…** is turned off, and the model is listed but turned off in the sheet, with the reason. A LoRA's changes to a weight are small, much smaller than the steps between the values an 8-bit model can store, so writing them back in 8 bits would round most of each change away. To get a small model with a LoRA built in:

1. Merge the LoRAs into the full-precision model (for MiniMax H3 Image, the full-precision file its install converts first; turn off **Move the full-precision copy to the Trash afterwards** to keep it).
2. Select the new model and use [Make 8-bit Copy](#make-8-bit-copy-moss-minimax-h3-longcat-and-ideogram-4-models) on it: **Make 8-bit SH Copy** (or 8-bit S) for MiniMax H3 Image, **Make 8-bit Copy** or **Make 8-bit S Copy** for MOSS Image, **Make 8-bit S Copy** for MiniMax H3 and LongCat-Video Avatar, any of the four for Ideogram 4. The copy is quantized from the merged weights, so it keeps the LoRA as well as an 8-bit copy of the model keeps the model, and its details show the same **Merged From** recipe. Other families have no 8-bit copy in Atelier; their merged model stays full size.

To merge:

1. Check the **Model**. The sheet says how its weights are stored.
2. Click **Add LoRA…** and pick a LoRA. Only downloaded LoRAs made for the model's family are offered. Set its weight with the slider or type it (1 is the LoRA as trained). Add more the same way; the minus button removes one. Under each LoRA the sheet says how many of its layers fit the model. A LoRA that doesn't fit has to be removed before you can merge.
3. Name the new model (it starts as "Model + LoRA + LoRA…") and pick the **Folder** it goes in (the **Add To** folder at first). The sheet shows the file name, about how large it will be and the free space. The file is named after the model's and the LoRAs' files, such as `minimax_h3_image_pruned_h3_image_lira_v01_000001360_f16.ckpt`, whatever you name the model; an 8-bit copy of it ends in `_i8xh.ckpt` or `_i8x.ckpt` instead.
4. Click **Merge**. Progress shows in the sheet and in the model's details; you can close the sheet and keep working. **Cancel Merge** stops it and removes what was written. The merge waits for a running generation and runs before the next one.

When it's done, the sheet closes (if it's still open) and selects the new model. It's offered in Create, with the model's settings, family, text encoder and VAE. Its details show **Merged From**: the model and each LoRA with its weight. If a LoRA has trigger words, they're kept in the new model's description; type them in the prompt yourself.

- LoRA, LoHa and LoKr files can be merged. Only the model's own weights change: a LoRA's text-encoder parts (some SDXL and FLUX.1 LoRAs have them) aren't merged, and the sheet says so.
- The new model is the same kind of file as the model, about the same size, and its file name ends in `_f16.ckpt`.
- On the same drive, the new file shares the unchanged weights with the model's file (an APFS clone), so it takes only the space of what changed until either file is changed or deleted. On another drive it's a full copy. A model that keeps its weights in a separate `-tensordata` file (as [JIT Weights Loading](settings.md) leaves it) shares nothing that way: its weights are all written into the new model's own `-tensordata`.
- A few model files are stored in a form that can't be written into. **Merge** is turned off for them and the sheet says why.

## LoRAs

Click **LoRAs** in the sidebar. **Family** filters the list by the model family each LoRA was made for. A LoRA imported for both MiniMax H3 Image and H3 video is listed under either family.

Converting a LoRA to 8-bit in Draw Things deletes the original file and leaves the copy without its trigger words. Atelier treats the two as one LoRA: it shows the copy, with the original's trigger words if the copy has none, and the original's name if the copy's is only its file name. A yellow warning means a LoRA's file can't be found in any models folder.

### Importing a LoRA

1. Click **Import…**, choose **Choose Files…** and pick `.safetensors` LoRA files, or drop them on the list. **From Hugging Face Link…** downloads one first; see [Importing from a Hugging Face link](#importing-from-a-hugging-face-link).
2. For each file, check the name, add its **trigger words** (the words it was trained on, which bring it in; separate several with commas, main one first; Create puts them in front of the prompt for you, with only the first turned on until you turn on others, see [LoRAs](creating-images.md#loras)), and leave **Model family** on **Detect automatically** unless detection picks the wrong one.
3. Optionally change the file's **scale factor**, the number after its trigger words (see below).
4. Import. The LoRA is converted, saved in the folder chosen in **Add To** and registered in that folder's `atelier-models.json`. It's usable right away; no relaunch needed.

MiniMax H3 Image and MiniMax H3 (video) LoRAs have weights with the same names and shapes, so detection alone can't tell them apart. A LoRA whose file says it was trained on H3 Image (ai-toolkit writes this) imports as MiniMax H3 Image. For any other H3 LoRA, Atelier asks which model it's for when you click **Import**, before anything is converted: **MiniMax H3 Image**, **MiniMax H3 (Video)** or **Both**, for a LoRA that works with either; **Don't Import** skips that file. Picking a family in **Model family**, which also offers **MiniMax H3 Image and Video**, skips the question.

A LoRA imported for **Both** shows "MiniMax H3 Image and Video" as its family and is offered in Create for both models; Atelier hands it to the engine as the right one for each generation. It's converted once, as an H3 video LoRA, and Atelier notes the H3 Image half under its own `atelier_also_versions` key in `atelier-models.json`. Draw Things doesn't read that file, so it doesn't see LoRAs imported in Atelier. To change which models a LoRA is for, import it again, then move the old one to the Trash.

#### Scale factor

The scale factor multiplies the LoRA's effect and is baked into the converted file, as in Draw Things' import. 1 keeps the LoRA as trained, 0.5 halves its effect and 2 doubles it. It must be above 0.

- Trainers scale a LoRA by its alpha ÷ rank (`network_alpha` ÷ `network_dim` in kohya's scripts). When the file stores alpha, as most do, the import already applies alpha ÷ rank, so a LoRA trained at rank 32 with alpha 16 needs no change. The scale factor is applied on top of that.
- If a LoRA was trained with alpha different from rank but its file doesn't store alpha, set the scale factor to alpha ÷ rank.
- Also use it for a LoRA that's always too strong or too weak at weight 100%. The LoRA's weight in Create multiplies it the same way at generation time; the scale factor changes what 100% means, so you don't have to set the weight each time.
- To change the scale factor later, import the original file again.

### MOSS Image Edit LoRAs

LoRAs trained with the [MOSS Image Edit trainer](https://github.com/Chenkin-x/Moss-Image-Edit) turn MOSS Image into an edit model. Import the trainer's `.safetensors` file like any other LoRA: Atelier renames its tensors so the engine can read them and registers it as an edit LoRA. Pick a MOSS Image model and turn the LoRA on. It works in **Edit**, and moodboard images are references in **Generate** too:

- The canvas is the first reference image, and each moodboard image with a weight above 0% is another one after it. Weight is on or off: any weight above 0% counts the same.
- Write the change as a plain instruction ("change her shirt to bright red", "make the background a sunny beach, keep the person").
- Edits of a single image work well. Edits that combine images, such as "put the jacket from image 2 on the woman in image 1", usually give back the first image unchanged: Atelier sends every reference, but the released LoRA was trained on single-image edits. A LoRA trained on multi-image edits (the trainer supports up to 4 references) may do better.
- MOSS Image's usual steps and Guidance apply.

### Managing LoRAs

Select a LoRA to rename it or change its trigger words (commas separate them; each becomes a toggle under the LoRA in Create, where the first starts on, so put the main one first), then click **Save** (or **Revert**). **Reveal in Finder** (on iPad, **Show in Files**, which opens its folder) shows its file, and **Move to Trash** deletes the file and removes it from Atelier's list. **Move To** moves its file to another models folder, with its entry in Atelier's list, the same way as [moving a model](#moving-between-folders).

Select several LoRAs the same way as [models](#selecting-several) (⌘-click, ⇧-click, ⌘A, or **Select** on iPad) to reveal, move or trash them together. The inspector shows how many, their size, any whose file is missing, and their folders and family; renaming and trigger words are for one LoRA at a time.

To use a LoRA, add it in the inspector's LoRAs section in Create; see [Creating images](creating-images.md#loras).

Atelier never writes Draw Things' `custom.json` or `custom_lora.json`. Its own changes go in `atelier-models.json` in the same folder, which it writes in one step from a fresh read, and never over a file it can't read. Renaming a LoRA that came from Draw Things' list, or changing its trigger words, saves a full copy of its entry there, which wins from then on. See [Keeping in sync with Draw Things](getting-started.md#keeping-in-sync-with-draw-things).
