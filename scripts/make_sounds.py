"""Makes the start / stop recording sounds: Resources/Sounds/record-start.wav, record-stop.wav (synthesized here, nobody else's sound effects).
Usage: python3 -I scripts/make_sounds.py
The feel we want: not annoying even dozens of times a day — very short (about 70 ms), soft, low and dull, like a light tap on wood;
start a little higher than stop ("started" goes up, "stopped" goes down), so you can tell them apart without looking."""
import math, os, struct, wave

RATE = 48_000
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources", "Sounds")


def tock(freq, length=0.075, decay=0.016, gain=0.32, glide=0.0):
    """One "tock": a fast-decaying fundamental + a high partial that dies away quickly (the wood), a 2 ms fade-in so it doesn't click, and a final one-pole low-pass to dull it"""
    n = int(RATE * length)
    out, phase1, phase2, lp = [], 0.0, 0.0, 0.0
    for i in range(n):
        t = i / RATE
        f = freq * (1 + glide * min(1, t / 0.03))               # pitch glides slightly over the first 30 ms
        phase1 += 2 * math.pi * f / RATE
        phase2 += 2 * math.pi * f * 2.76 / RATE                  # second partial of a xylophone-like bar
        env = math.exp(-t / decay)
        attack = 0.5 - 0.5 * math.cos(math.pi * min(1, t / 0.002))
        x = attack * (env * math.sin(phase1) + 0.18 * math.exp(-t / (decay * 0.35)) * math.sin(phase2))
        lp += (x - lp) * 0.33                                    # one-pole low-pass at about 3 kHz
        tail = 1 if i < n - 240 else (n - i) / 240               # 5 ms fade-out at the end
        out.append(lp * gain * tail)
    return out


def write(name, samples):
    os.makedirs(OUT, exist_ok=True)
    with wave.open(os.path.join(OUT, name), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", int(max(-1, min(1, s)) * 32767)) for s in samples))


write("record-start.wav", tock(740, glide=0.04))    # a bit higher, the tail rises slightly
write("record-stop.wav", tock(520, glide=-0.05))    # a bit lower, the tail falls slightly
print("ok")
