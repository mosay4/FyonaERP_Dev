"""Synthesizes the Gold Wallet NOTIFICATION sounds (no third-party audio, no licences):
bell-like partials with soft attack and exponential decay.
Run: python3 tools/gold/make_sounds.py  (writes assets/audio/gold_*.wav and
the Android/iOS notification copies)."""
import math
import random
import struct
import wave
from pathlib import Path

# Small on purpose (APK size gate): 16 kHz, 8-bit with dither.
RATE = 16000


def bell(freq, start, dur, amp=0.5):
    partials = [(1, 1.0), (2.0, 0.45), (3.01, 0.22), (4.2, 0.12), (5.43, 0.06)]
    out = {}
    n0, n = int(start * RATE), int(dur * RATE)
    for i in range(n):
        t = i / RATE
        env = (1 - math.exp(-t * 180)) * math.exp(-t * 4.2)
        v = sum(a * math.sin(2 * math.pi * freq * m * t) * math.exp(-t * m * 1.3) for m, a in partials)
        out[n0 + i] = amp * env * v / 1.85
    return out


def shimmer(start, dur, amp=0.12):
    out = {}
    n0, n = int(start * RATE), int(dur * RATE)
    for i in range(n):
        t = i / RATE
        env = math.sin(math.pi * min(1, t / dur)) ** 2
        v = sum(math.sin(2 * math.pi * f * t + f) for f in (2637, 3136, 3520, 4186)) / 4
        out[n0 + i] = amp * env * v * (0.6 + 0.4 * math.sin(2 * math.pi * 11 * t))
    return out


def render(parts, length):
    buf = [0.0] * int(length * RATE)
    for p in parts:
        for i, v in p.items():
            if i < len(buf):
                buf[i] += v
    peak = max(1e-9, max(abs(x) for x in buf))
    gain = 0.89 / peak
    fade = int(0.03 * RATE)
    for i in range(fade):
        buf[-1 - i] *= i / fade
    return [x * gain for x in buf]


def write(path, samples, rate=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(1)
        w.setframerate(rate or RATE)
        rnd = random.Random(7)
        w.writeframes(bytes(
            max(0, min(255, int(round(128 + max(-1, min(1, s)) * 127 + rnd.random() - rnd.random()))))
            for s in samples))


C5, E5, G5, C6, E6, G6, A5, D6 = 523.25, 659.25, 783.99, 1046.5, 1318.5, 1568.0, 880.0, 1174.7
SOUNDS = {
    # Price went up: a bright rising arpeggio.
    "gold_up": render([bell(C6, 0, 1.0), bell(E6, 0.09, 1.0), bell(G6, 0.18, 1.1), shimmer(0.15, 0.6)], 1.3),
    # Price went down: a soft falling third, never alarming.
    "gold_down": render([bell(G5, 0, 1.1, 0.45), bell(E5, 0.14, 1.1, 0.45), bell(C5, 0.28, 1.2, 0.4)], 1.5),
    # An opportunity: two sparkling chimes with a glint.
    "gold_opportunity": render([bell(A5, 0, 0.9), bell(D6, 0.12, 0.9), bell(A5 * 2, 0.36, 1.0, 0.35),
                                shimmer(0.0, 0.9, 0.16)], 1.4),
    # Risk / event: two low, calm pulses.
    "gold_alert": render([bell(C5 / 2 * 1.5, 0, 0.7, 0.55), bell(C5 / 2 * 1.5, 0.32, 0.8, 0.5)], 1.2),
    # Opening the wallet: a warm shimmer.
    "gold_open": render([shimmer(0, 0.8, 0.2), bell(E6, 0.18, 0.9, 0.3), bell(G6, 0.3, 0.9, 0.25)], 1.1),
}

if __name__ == "__main__":
    # In-app sounds are synthesised on the device (gold_sounds.dart); only
    # the OS notification sounds ship as files. Android (counts toward the
    # APK size gate): 8 kHz 8-bit, first 0.6 s. iOS: as rendered.
    root = Path(__file__).resolve().parents[2]
    for name, s in SOUNDS.items():
        if name == "gold_open":
            continue
        write(root / "ios/Runner" / f"{name}.wav", s)
        step = RATE // 8000
        head = s[: int(0.6 * RATE)]
        # Average each pair: a crude low-pass so high partials don't alias.
        short = [sum(head[i:i + step]) / step for i in range(0, len(head) - step + 1, step)]
        fade = int(0.08 * 8000)
        for i in range(fade):
            short[-1 - i] *= i / fade
        write(root / "android/app/src/main/res/raw" / f"{name}.wav", short, rate=8000)
    print("ok", [n for n in SOUNDS if n != "gold_open"])
