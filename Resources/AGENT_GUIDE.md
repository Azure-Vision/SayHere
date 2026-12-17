# How to read a Say Here recording

The user recorded themselves talking while operating their screen with the mouse, to explain a problem or a request to you. The text you received is that recording, turned into text. When you get this format again in the same conversation, you don't need to reread this guide.

Action words and notes are written in the user's app language (English, 中文, 日本語, Español…). The structure is always the same.

## Format

```
> Pointing at text「Invalid email」 (00:07-00:09, Safari, screenshot: `/Users/x/.sayhere/x7w4/1.jpg`)

This error message here is wrong.

> Select "Submit" (00:14-00:15, Safari, screenshot: `/Users/x/.sayhere/x7w4/2.jpg`)
```

- A line without `>`: what the user said (several lines 1. 2. 3. when they list items). Consecutive sentences without actions in between are joined into one paragraph. The text may already be cleaned up (recognition errors fixed, filler words removed), or it may still contain words misheard as similar-sounding ones; read it together with the screen.
- A line starting with `>`: a mouse action. In parentheses: when it happened (mm:ss, or mm:ss-mm:ss for drags and pointing), the app, and the screenshot: the word for "screenshot" in the user's language and a colon (`screenshot:`, `截图：`, `スクリーンショット：`…) followed by its absolute path in backticks. Recordings from Say Here 0.7.1 and earlier have just the path, without that word. Actions right above a paragraph happened while the user was saying it (within about 1 second), so you see what they pointed at before what they said about it; when the user says "this" or "here", they usually mean where these actions happened. Actions not next to any paragraph (like the selection above, done after they stopped talking) were done while the user was not speaking; everything is in time order. Recordings from Say Here 0.4.7 and earlier put a paragraph's actions right below it instead.
- Several screens: the video records only the screen where the recording started. Actions on another screen are listed too, with a screenshot of their own screen (`N-full.jpg` is then that screen, not the recorded one); `screen` in `events.jsonl` says which screen. Such an action occasionally has no screenshot; it is not in `rec.mp4` either, so check `screen` in `events.jsonl` instead of looking for it in the video. Say Here 0.7.2 also named the screen in the parentheses (e.g. ``(00:07, Safari, screen “DELL U2720Q”, screenshot: `/…/1.jpg`)``).
- Preparatory actions are left out. Clicks and scrolling are not recorded; only drags (mostly text selections) and pointing. The full log is in `events.jsonl` (`shown: false` marks the omitted ones).

## Actions

- **Click / double-click / triple-click / right-click**, possibly followed by the element clicked, e.g. `button「Submit」`, `link「Pricing」`: only in recordings from Say Here 0.7.2 and earlier. Newer recordings don't record clicks.
- **Double-click / triple-click to select "…"**: the word or line selected; also only in recordings from Say Here 0.7.2 and earlier.
- **Select "…"**: text the user selected by dragging, read through macOS accessibility, so it is exact. **Select (OCR) "…"** was recognized from the screenshot and may contain errors.
- **Drag**: dragging without selecting text, e.g. moving a window or a file.
- **Pointing at / Pointing here**: where the user wiggled or circled the mouse while talking (like a laser pointer), or, if they chose so in settings, moved the mouse while holding a key (then the trail is exactly what they traced while holding it). "Pointing at" is followed by the element under the cursor; "Pointing here" means it could not be named, so look at the screenshot. Say Here 0.7.1 and earlier wrote "Point at" / "Point". Say Here 0.6.1 and earlier also listed a cursor that merely rested somewhere as "Point at" (its screenshot has a ring instead of a trail); treat those as weak hints, the user may not have meant to point.
- **Check mark on … / Cross on …**: the laser trail was clearly a check mark (✓) or a cross (✗), possibly followed by the element at the centre of the drawing. A check mark usually means the user approves or confirms that thing; a cross may mean it is wrong or should be removed, but read it together with what they said. Recognition is cautious: when unsure it stays "Pointing at" / "Pointing here".
- **Arrow pointing at …**: the laser trail was an arrow. The element is read at the arrowhead's tip, not at the middle of the trail: the tip is what the user pointed at, and the shaft only shows the direction. The screenshot shows the whole arrow.
- **Scroll up / down**: only in recordings from Say Here 0.6.x and earlier; the screenshot shows the screen after scrolling stopped. Newer recordings don't record scrolling.
- Inside quotes, ⏎ marks a line break; list items (starting with •, 1. etc.) are separated by a space. Content longer than 200 characters is cut off and ends with "……".

## Screenshots

- `N.jpg`: a crop around the action, about 1/3 of the screen in width and height. Marks use the user's pointer color (red by default): a circle is a click (only in recordings from 0.7.2 and earlier); a comet-like curve is the pointing trail (the thick end is the newest position, the bright dot is where it stopped); a ring (blue, or orange when the pointer color is blue; dashed since 0.5.0), only in recordings from 0.6.1 and earlier, is where the cursor rested; a translucent line is a drag path (filled dot = start, hollow circle = end).
- `N-full.jpg`: the full screen at the same moment. Open it when you need the whole picture.
- `N.txt`: OCR text of the full screen at that moment, useful for searching what was on screen.
- Screenshots cost tokens. Skip them when the text is already clear.

## Other files in the screenshot folder

- `rec.mp4`: the full screen recording with microphone audio, in the same folder as the screenshots (when there are no screenshots, its path is on the last line of the text). It is kept for 1 day by default. You can't watch video directly; to see a moment, extract frames with ffmpeg (`-ss` is in seconds):
  ```
  ffmpeg -v error -ss 12.5 -i <folder>/rec.mp4 -frames:v 1 -y <folder>/t12.5.jpg
  ffmpeg -v error -ss 10 -t 3 -i <folder>/rec.mp4 -vf fps=2 -y <folder>/t10_%02d.jpg   # 10–13 s, 2 frames per second
  ```
- `transcript.json`: the speech with timestamps. For cleaned-up sentences, `raw` is the original recognition result.
- `events.jsonl`: raw mouse events. Coordinates are video pixels with the origin at the top left. `kind: point` is wiggle-pointing (laser); its `path` is the trail as `[t, x, y]`, and `shape` (`check`, `cross` or `arrow`) is set when the trail was recognized as that drawing — for `arrow`, `x`/`y` are the arrowhead's tip. An action on another screen has `screen` (its name) and `screenSize` (its screenshot's pixel size); its coordinates are pixels of that screenshot. Recordings from older versions may also have `hover` (the cursor resting), which is never listed.
