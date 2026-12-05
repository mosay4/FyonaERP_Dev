"""Synthesizes the money-movement cues (22.05 kHz mono 16-bit), original
FYONA sounds (license-free), stdlib only, same helpers as product_sounds.py.

- money_in.wav   income / deposit: calm rising two-note glass chime with a
                 soft coin shimmer — «added» (~620 ms).
- money_out.wav  expense / withdrawal: soft falling two-note felt tone with a
                 short airy release — «taken out», never alarming (~520 ms).
Both are quiet (peak ~0.36) and low-passed: elegant, no harsh highs.
Usage: python3 tools/money_sounds.py assets/audio
"""
import sys

import product_sounds as ps


def money_in():
    x = ps.buf(640)
    glass = ((1.0, 1.0), (2.0, 0.22), (3.01, 0.08))
    ps.add(x, ps.tone(784, 360, attack_ms=6, tau=0.14, partials=glass), 0, 0.7)       # G5
    ps.add(x, ps.tone(1175, 520, attack_ms=6, tau=0.2, partials=glass), 110, 0.8)     # D6
    ps.add(x, ps.tone(2349, 260, attack_ms=8, tau=0.09), 150, 0.12)                   # shimmer
    ps.write('money_in.wav', ps.lowpass(x, 5200), peak=0.36)


def money_out():
    x = ps.buf(540)
    felt = ((1.0, 1.0), (2.0, 0.12), (3.0, 0.04))
    ps.add(x, ps.tone(659, 300, attack_ms=8, tau=0.11, partials=felt, glide=-0.02), 0, 0.75)    # E5
    ps.add(x, ps.tone(440, 420, attack_ms=10, tau=0.16, partials=felt, glide=-0.03), 120, 0.8)  # A4
    ps.write('money_out.wav', ps.lowpass(x, 3800), peak=0.34)


if __name__ == '__main__':
    money_in()
    money_out()
