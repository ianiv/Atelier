#!/bin/bash
# Screenshots the screens, tool modes, sheets and popovers of a Debug iPad simulator build at a
# range of window sizes, for checking layouts. The simulator can't be resized from a script, so each
# launch passes -AtelierWindowSize and the app draws itself in a window that size at the top left of
# the screen, scaled down to fit when larger, on a gray background (LayoutCheckFrame, Debug only).
# Each shot's content is set up by the app itself: sample images, and the steps -AtelierStage names
# (LayoutStage in SampleData.swift). The models and LoRAs are empty sparse files in the simulator's
# own Documents/Models, which the app only lists.
# Usage: ipad-layout-shots.sh [output folder] (default build/layout-shots)
#   SHOTS="create models"   only these shots (names below; default all)
#   SIZES="13-portrait 1032 1376"   only these sizes, one per line; "native 0 0" is the real screen,
#                           upright, with its safe areas
#   TEXT_SIZE=extra-extra-large   a Dynamic Type size (simctl ui content_size), put back after
#   SIMULATOR=<udid>, WAIT=<seconds before each shot> (default 6, and 25 in the Video Editor, which
#                           prepares its clips first)
# Needs: Scripts/build.sh Debug ipad-sim, and an iPad simulator on iPadOS 27 (default the last listed
# iPad Pro 13-inch, whose screen is 1032x1376 points). A simulator this boots is shut down after.

set -e
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
cd "$PROJECT_ROOT"
OUT="${1:-build/layout-shots}"
mkdir -p "$OUT"
if [ -z "$DEVELOPER_DIR" ] && ! xcodebuild -version >/dev/null 2>&1; then
  export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
APP=build/Atelier-iPadSimulator.app
BUNDLE=ca.blogaholics.Atelier
DEVICE="${SIMULATOR:-$(xcrun simctl list devices available | grep -E 'iPad Pro 13-inch' | grep -oE '[0-9A-F-]{36}' | tail -1)}"
[ -n "$DEVICE" ] || { echo "error: no iPad simulator" >&2; exit 1; }
if xcrun simctl boot "$DEVICE" 2>/dev/null; then trap 'xcrun simctl shutdown "$DEVICE" 2>/dev/null || true' EXIT; fi
xcrun simctl bootstatus "$DEVICE" -b >/dev/null
xcrun simctl install "$DEVICE" "$APP"
xcrun simctl ui "$DEVICE" content_size "${TEXT_SIZE:-large}"

# Placeholder models and LoRAs, with names as long as real ones.
DATA="$(xcrun simctl get_app_container "$DEVICE" "$BUNDLE" data)"
[ -d "$DATA/Documents" ] || { echo "error: no app container" >&2; exit 1; }
MODELS="$DATA/Documents/Models"
mkdir -p "$MODELS"
for file in sd_xl_base_1.0_f16.ckpt qwen_image_edit_2511_q8p.ckpt minimax_h3_ref2va_q8p.ckpt \
  moss_image_sft_q8p.ckpt ltx_2.3_22b_distilled_1.1_q8p.ckpt film_grain_xl_lora_f16.ckpt \
  studio_portrait_xl_lora_f16.ckpt watercolor_xl_lora_f16.ckpt; do
  [ -f "$MODELS/$file" ] || mkfile -n 2g "$MODELS/$file"
done
cat > "$MODELS/atelier-models.json" <<'JSON'
{"format":1,"models":[],"vaes":[],"loras":[
{"name":"Film Grain and Halation XL (Night Photography) v2.1","file":"film_grain_xl_lora_f16.ckpt","prefix":"analog film photo, heavy grain, halation","version":"sdxl_base_v0.9"},
{"name":"Studio Portrait XL","file":"studio_portrait_xl_lora_f16.ckpt","prefix":"studio portrait","version":"sdxl_base_v0.9"},
{"name":"Watercolor XL","file":"watercolor_xl_lora_f16.ckpt","prefix":"","version":"sdxl_base_v0.9"}]}
JSON

# name width height: full-screen 13", 11" and mini in both orientations, Split View halves and
# thirds, what the keyboard leaves of a 13" in landscape, Stage Manager style windows, and about the smallest window iPadOS allows.
SIZES="${SIZES:-13-landscape 1376 1032
13-portrait 1032 1376
11-landscape 1210 834
11-portrait 834 1210
mini-landscape 1133 744
mini-portrait 744 1133
split-half 684 1032
split-third 450 1032
landscape-keyboard 1376 610
window-1100x800 1100 800
window-900x700 900 700
window-600x800 600 800
window-400x600 400 600
smallest 360 480}"

# name | section | -AtelierShow | -AtelierStage | other launch arguments
SDXL="model=sd_xl_base_1.0_f16.ckpt"
H3="model=minimax_h3_ref2va_q8p.ckpt"
TABLE="
create|Create||$SDXL
create-image|Create||$SDXL,prompt,image,tool=move,layer=mask
create-mask|Create||$SDXL,prompt,image,tool=brush,layer=mask,mask
create-paint|Create||$SDXL,prompt,image,tool=brush,layer=color,paint
create-select|Create||$SDXL,prompt,image,mask,selection
create-loras|Create||$SDXL,prompt,image,loras
create-references|Create||model=qwen_image_edit_2511_q8p.ckpt,prompt,image,moodboard=5,selection
create-video|Create||$H3,prompt,moodboard=3,video
create-layout|Create||model=moss_image_sft_q8p.ckpt,prompt,image,layout
create-style|Create||$SDXL,styles,useStyle,prompt,image
create-keyboard|Create||$SDXL,prompt,image,focus
create-running|Create||$SDXL,prompt,image,queue,running
create-error|Create||$SDXL,prompt,image,error
inspector|Create|inspector|$SDXL,prompt,image,loras
customizeInspector|Create|customizeInspector|$SDXL
savePreset|Create|savePreset|$SDXL
sizePopover|Create|sizePopover|$SDXL
loraPicker|Create|loraPicker|$SDXL
moodboardWeight|Create|moodboardWeight|model=qwen_image_edit_2511_q8p.ckpt
stylePicker|Create|stylePicker|$SDXL,styles
matchColors|Create||$SDXL,image,sheet=matchColors
keepUnchanged|Create||$SDXL,image,sheet=keepUnchanged
depthModel|Create||$SDXL,image,sheet=depthModel
upscaleImage|Create||$SDXL,image,sheet=upscaleImage
upscaleVideo|Create||$SDXL,sheet=upscaleVideo
viewer|Create||$SDXL,image,sheet=viewer
compactProject|Create|compactProject|$SDXL
queue|Queue||$SDXL,prompt,image,queue,running
history|History||
history-selected|History|historySelection|
history-several|History|historySelectionSeveral|video
newProject|History|newProject|
projectOutput|History|projectOutput|
deleteProject|History|deleteProject|
edit|Edit||edit
edit-crop|Edit||edit=crop
edit-heal|Edit||edit=heal
edit-compare|Edit||edit,compare=sideBySide
edit-inspector|Edit|inspector|edit
editStepPicker|Edit|editStepPicker|edit
profileName|Edit|profileName|edit
timeline|Video Editor||timeline
timeline-inspector|Video Editor|inspector|timeline
timelineSettings|Video Editor|timelineSettings|timeline
exportVideo|Video Editor|exportVideo|timeline
models|Models||selectModels
models-several|Models||selectModels=3
modelImport|Models|modelImport|
modelLink|Models|modelLink|
mergeLoRAs|Models|mergeLoRAs|
vaes|Models|vaes|
h3ImageInstall|Models|h3ImageInstall|
loras|LoRAs||selectLoRAs
loras-several|LoRAs||selectLoRAs=3
loraImport|LoRAs|loraImport|
loraLink|LoRAs|loraLink|
styles|Styles||styles,selectStyle
exportStyles|Styles|exportStyles|styles
styleViewer|Styles||styles,viewStyle
settings-models|Create|||-AtelierShowSettings YES -AtelierSettingsTab Models
settings-images|Create|||-AtelierShowSettings YES -AtelierSettingsTab Images
settings-performance|Create|||-AtelierShowSettings YES -AtelierSettingsTab Performance
settings-compute|Create|||-AtelierShowSettings YES -AtelierSettingsTab Compute
settings-about|Create|||-AtelierShowSettings YES -AtelierSettingsTab About
addServer|Create|addServer||-AtelierShowSettings YES -AtelierSettingsTab Compute
drawThingsImport|Create|drawThingsImport|
"

while read -r size width height; do
  while IFS='|' read -r shot section show stage extra; do
    [ -n "$shot" ] || continue
    if [ -n "$SHOTS" ]; then case " $SHOTS " in *" $shot "*) ;; *) continue ;; esac fi
    xcrun simctl terminate "$DEVICE" "$BUNDLE" 2>/dev/null || true
    # Start each shot with the inspector's default (shown), from the app's own preferences.
    prefs="$DATA/Library/Preferences/$BUNDLE.plist"
    [ -f "$prefs" ] && plutil -remove inspectorShown "$prefs" >/dev/null 2>&1 || true
    window=()
    [ "$size" = native ] || window=(-AtelierWindowSize "${width}x${height}")
    # A new sample project each time, and nothing on the moodboard.
    find "$DATA/Documents" -name 'Layout Sample.sqlite3*' -delete
    rm -rf "${DATA:?}/Library/Application Support/Atelier/Moodboard"
    # Sample images in a project of their own (SampleData.swift) and every model in Models.
    # shellcheck disable=SC2086
    xcrun simctl launch "$DEVICE" "$BUNDLE" "${window[@]}" \
      --project "Layout Sample" -section "$section" -AtelierSampleData YES -modelsFilter All -stylesGrid YES \
      -AtelierShow "${show:-none}" -AtelierStage "${stage:-}" $extra $EXTRA_ARGS >/dev/null
    wait=6
    [ "$section" != "Video Editor" ] || wait=25
    sleep "${WAIT:-$wait}"
    xcrun simctl io "$DEVICE" screenshot "$OUT/$shot-$size.png" >/dev/null 2>&1
  done <<< "$TABLE"
done <<< "$SIZES"
xcrun simctl terminate "$DEVICE" "$BUNDLE" 2>/dev/null || true
[ -z "$TEXT_SIZE" ] || xcrun simctl ui "$DEVICE" content_size large
echo "Screenshots in $OUT"
