"""Maintenance cue: a short mechanical ratchet then a soft two-note
"not now" chime (descending), quiet enough for a tap response."""
import math
import random
import struct
import wave
from pathlib import Path

root = Path(__file__).parent / 'assets' / 'audio'
rate = 11025
duration = .70
rng = random.Random(29)
samples = []
clicks = [0.0, .045, .09]          # ratchet: three tight clicks
tones = [(587.33, .16), (440.0, .29)]  # D5 → A4, a gentle "blocked" fall
for i in range(int(duration * rate)):
    t = i / rate
    v = 0.0
    for c in clicks:
        a = t - c
        if 0 <= a < .03:
            env = math.exp(-a * 260)
            v += .22 * env * (rng.uniform(-1, 1) * .55 + math.sin(2 * math.pi * 1800 * a) * .45)
    for f, d in tones:
        a = t - d
        if a >= 0:
            env = (1 - math.exp(-a * 90)) * math.exp(-a * 7.5)
            v += .14 * env * math.sin(2 * math.pi * f * a)
            v += .03 * env * math.sin(2 * math.pi * f * 2.01 * a)
    v *= min(1, (duration - t) / .08)
    samples.append(struct.pack('<h', int(max(-1, min(1, v)) * 32767)))
with wave.open(str(root / 'maintenance_lock.wav'), 'wb') as out:
    out.setnchannels(1)
    out.setsampwidth(2)
    out.setframerate(rate)
    out.writeframes(b''.join(samples))
print('maintenance_lock.wav', len(samples), 'samples')
