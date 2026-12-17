"""Translates Resources/i18n/en.json into the other UI languages (OpenRouter). Usage: python3 -I translate_i18n.py <i18n dir> [--full] [language code…]
By default only each language's missing keys (new text) are translated and existing ones stay; --full retranslates everything.
The key is read from the environment variable OPENROUTER_API_KEY. Each language is checked for the same keys and placeholders (%@ %d) as English, with one retry if they differ."""
import json, os, re, sys, urllib.request, concurrent.futures

DIR = sys.argv[1]
LANGS = {
    "zh-Hant": "Traditional Chinese (Taiwan)", "ja": "Japanese", "ko": "Korean", "es": "Spanish", "fr": "French",
    "de": "German", "it": "Italian", "pt-BR": "Brazilian Portuguese", "pt-PT": "European Portuguese", "ru": "Russian",
    "uk": "Ukrainian", "pl": "Polish", "nl": "Dutch", "sv": "Swedish", "da": "Danish", "nb": "Norwegian Bokmål",
    "fi": "Finnish", "cs": "Czech", "tr": "Turkish", "el": "Greek", "he": "Hebrew", "ar": "Arabic", "hi": "Hindi",
    "id": "Indonesian", "ms": "Malay", "th": "Thai", "vi": "Vietnamese", "ro": "Romanian", "hu": "Hungarian", "ca": "Catalan",
}
FULL = "--full" in sys.argv[2:]   # retranslate everything; by default only fill in missing keys
only = [a for a in sys.argv[2:] if a != "--full"]
en = json.load(open(os.path.join(DIR, "en.json"), encoding="utf-8"))
zh = json.load(open(os.path.join(DIR, "zh-Hans.json"), encoding="utf-8"))
KEY = os.environ["OPENROUTER_API_KEY"]
MODEL = "google/gemini-3.5-flash"

def placeholders(s):
    # %@ %d and positional ones like %1$@, counted by type
    return sorted(re.sub(r"%\d\$", "%", m) for m in re.findall(r"%(?:\d\$)?[@d]", s))

def prompt(code, name, subset):
    return f"""You localize the user interface of a macOS menu-bar app called "Say Here" (tagline: "Show what you mean, to your team or your AI."). The user talks while pointing and clicking on their screen; the app records it and turns it into text plus screenshots for an AI agent or for colleagues.

Translate every value of the English JSON below into {name} ({code}). The Simplified Chinese version is given only as a second reference for meaning.

Rules:
- Output only one JSON object with exactly the same keys.
- Keep placeholders exactly: %@ (text) and %d (number), the same number of each. If the grammar of {name} needs a different order, use positional forms like %1$@ and %2$@ (never reorder plain %@).
- Keep these unchanged: Say Here, fn, ⌘V, ⌥⌘R, OpenRouter, API Key, session.md, OCR, Wispr Flow, GB.
- Use Apple's official macOS {name} names for System Settings, Privacy & Security, Screen & System Audio Recording, Microphone, Accessibility, Keychain, Finder, Emoji & Symbols, Dictation, input source, "Do Nothing".
- Natural, concise, friendly macOS style; follow {name} capitalization conventions for menus.
- Keys starting with "out.", "act.", "clip." are written into text that the user pastes to an AI agent or to colleagues: keep them short and neutral.
- "clip.refs" wraps text in parentheses: for languages written with spaces, keep the form " (%@)" with a leading space; for Japanese or Chinese use full-width "（%@）" without a space.
- "clip.listSep" is the separator between items in a list (", " or the language's own, such as "、" in Japanese/Chinese). "clip.imageRef" is a short label like "image 3"; "clip.inlineImage" is that label preceded by the language's comma and space.
- Keep line breaks (\\n) where they are.

English:
{json.dumps(subset, ensure_ascii=False, indent=1)}

Simplified Chinese (reference):
{json.dumps({k: zh[k] for k in subset if k in zh}, ensure_ascii=False, indent=1)}"""

def call(code, name, subset):
    body = {"model": MODEL, "messages": [{"role": "user", "content": prompt(code, name, subset)}],
            "temperature": 0.2, "response_format": {"type": "json_object"}, "max_tokens": 16000}
    req = urllib.request.Request("https://openrouter.ai/api/v1/chat/completions", data=json.dumps(body).encode(),
                                 headers={"Authorization": f"Bearer {KEY}", "Content-Type": "application/json", "X-Title": "Say Here"})
    with urllib.request.urlopen(req, timeout=300) as r:
        data = json.load(r)
    text = data["choices"][0]["message"]["content"]
    text = text[text.index("{"): text.rindex("}") + 1]
    return json.loads(text), data.get("usage", {}).get("cost", 0)

def check(out, want):
    problems = []
    if set(out) != set(want):
        problems.append(f"keys differ: missing {sorted(set(want) - set(out))[:5]} extra {sorted(set(out) - set(want))[:5]}")
    for k, v in want.items():
        if k in out and placeholders(out[k]) != placeholders(v):
            problems.append(f"{k}: {out[k]!r}")
    return problems

def work(code):
    name = LANGS[code]
    total = 0
    path = os.path.join(DIR, f"{code}.json")
    existing = json.load(open(path, encoding="utf-8")) if os.path.exists(path) and not FULL else {}
    missing = {k: v for k, v in en.items() if k not in existing}
    if not missing:
        return f"{code}: up to date"
    for attempt in range(2):
        try:
            out, cost = call(code, name, missing)
            total += cost or 0
        except Exception as e:
            problems = [f"error {e}"]
            continue
        problems = check(out, missing)
        if not problems:
            merged = {**existing, **out}
            json.dump({k: merged[k] for k in en}, open(path, "w", encoding="utf-8"), ensure_ascii=False, indent=2)
            return f"{code}: ok, {len(missing)} keys (${total:.4f})"
    return f"{code}: FAILED {problems[:3]}"

codes = only or list(LANGS)
with concurrent.futures.ThreadPoolExecutor(6) as ex:
    for line in ex.map(work, codes):
        print(line, flush=True)
