"""生成开始 / 结束录制的提示音：Resources/Sounds/record-start.wav、record-stop.wav（自己合成，不用别人的音效）。
用法：python3 -I scripts/make_sounds.py
想要的感觉：一天响几十次也不烦——很短（约 70 毫秒）、很轻、偏低、发钝，像轻轻敲一下木头；
开始比结束高一点（“开始了”往上，“停了”往下），不看屏幕也分得出来。"""
import math, os, struct, wave

RATE = 48_000
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources", "Sounds")


def tock(freq, length=0.075, decay=0.016, gain=0.32, glide=0.0):
    """一声“哒”：基音快速衰减 + 一点很快就消失的高次泛音（木头感），开头 2 毫秒淡入免得“啪”一声，最后一阶低通让它发钝"""
    n = int(RATE * length)
    out, phase1, phase2, lp = [], 0.0, 0.0, 0.0
    for i in range(n):
        t = i / RATE
        f = freq * (1 + glide * min(1, t / 0.03))               # 前 30 毫秒音高轻微滑动
        phase1 += 2 * math.pi * f / RATE
        phase2 += 2 * math.pi * f * 2.76 / RATE                  # 木琴类的第二泛音
        env = math.exp(-t / decay)
        attack = 0.5 - 0.5 * math.cos(math.pi * min(1, t / 0.002))
        x = attack * (env * math.sin(phase1) + 0.18 * math.exp(-t / (decay * 0.35)) * math.sin(phase2))
        lp += (x - lp) * 0.33                                    # 约 3 kHz 的一阶低通
        tail = 1 if i < n - 240 else (n - i) / 240               # 最后 5 毫秒淡出
        out.append(lp * gain * tail)
    return out


def write(name, samples):
    os.makedirs(OUT, exist_ok=True)
    with wave.open(os.path.join(OUT, name), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(b"".join(struct.pack("<h", int(max(-1, min(1, s)) * 32767)) for s in samples))


write("record-start.wav", tock(740, glide=0.04))    # 稍高、尾音微微上扬
write("record-stop.wav", tock(520, glide=-0.05))    # 稍低、尾音微微下沉
print("ok")
