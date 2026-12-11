# Windows scanner lab

Runs FYONA's real screens, with its real encrypted store, against scanners
that Windows itself sees as devices. **For test machines only** (it installs a
test-signed driver); nothing here is part of the app or its setup file.

* `driver/` — a virtual HID device (UMDF): an HID POS scanner served by
  Windows' own scanner driver, a keyboard-type scanner and an ordinary keyboard.
* `labscan.cpp` — plays what the devices send, and brings another program to
  the front.
* com0com — a pair of virtual COM ports.
* `lab_main.dart` — the checks. Result: one line each in `%FYONA_LAB_LOG%`.

What this does not replace: a physical scanner (radio pairing, cable faults,
each maker's firmware and setup barcodes).
