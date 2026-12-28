"""Speeds up bob's case fans while a graphics card is hot. Run by
gpu-case-fans.service.

The board only listens to its own sensors: with three RTX 3060s at full load it
left the case fans at 1400-2300 rpm out of 5300 while the card on the M.2
adapter slowed itself down at 87 C (2026-12-28). So the hottest card decides:
the BMC goes to its Full mode at WARM, well before that, and back to Standard
at CALM. Nothing here touches the cards: no power cap, no fan setting.

Full mode only, no duty in between: the board wipes a duty sent while it is
still changing mode (2026-12-24), and 60 % was not enough then.

`release` gives the fans back to the board: also run by systemd after any stop,
a kill included.
"""
import ctypes
import os
import signal
import subprocess
import sys
import time

WARM, CALM = 70, 58         # Celsius; the 3060s slow down at 87
PERIOD = 2                  # seconds between two readings
RECHECK = 30                # seconds between two looks at the BMC's mode
STANDARD, FULL = 0, 1       # Supermicro X11 fan modes


def wanted(celsius, mode):
    """The mode the fans should be in, from the hottest card and the mode asked last."""
    if celsius >= WARM:
        return FULL
    if celsius <= CALM:
        return STANDARD
    return mode


def bmc(*raw):
    """A Supermicro fan command: its answer, or None. A busy BMC must not stop the watch."""
    try:
        done = subprocess.run([os.environ["IPMITOOL"], "raw", "0x30", "0x45", *raw],
                              capture_output=True, text=True, timeout=20)
    except subprocess.TimeoutExpired:
        print("BMC: no answer in 20 s", flush=True)
        return None
    if done.returncode:
        print(f"BMC: {done.stderr.strip()}", flush=True)
        return None
    return done.stdout.strip()


def set_mode(mode):
    return bmc("0x01", f"0x{mode:02x}") is not None


def read_mode():
    answer = bmc("0x00")
    return int(answer, 16) if answer else None


class Cards:
    """The temperatures of every NVIDIA card, through NVML."""

    def __init__(self):
        self.nvml = ctypes.CDLL("/run/opengl-driver/lib/libnvidia-ml.so.1")
        self.nvml.nvmlErrorString.restype = ctypes.c_char_p
        self.check(self.nvml.nvmlInit_v2(), "init")
        count = ctypes.c_uint()
        self.check(self.nvml.nvmlDeviceGetCount_v2(ctypes.byref(count)), "count")
        self.cards = []
        for index in range(count.value):
            card = ctypes.c_void_p()
            self.check(self.nvml.nvmlDeviceGetHandleByIndex_v2(index, ctypes.byref(card)), "card")
            self.cards.append(card)
        if not self.cards:
            raise RuntimeError("no card")

    def check(self, code, what):
        if code:
            raise RuntimeError(f"{what}: {self.nvml.nvmlErrorString(code).decode()}")

    def hottest(self):
        readings = []
        for card in self.cards:
            value = ctypes.c_uint()
            self.check(self.nvml.nvmlDeviceGetTemperature(card, 0, ctypes.byref(value)), "temperature")
            readings.append(value.value)
        return max(readings)


def watch(hottest, sleep=time.sleep, clock=time.monotonic):
    mode = None             # unknown: the first reading always sets it
    looked = clock()
    while True:
        celsius = hottest()
        goal = wanted(celsius, STANDARD if mode is None else mode)
        if goal != mode:
            # On a failure `mode` stays as it was, so the next turn tries again.
            if set_mode(goal):
                mode, looked = goal, clock()
                print(f"case fans {'at 100 %' if goal else 'standard'} ({celsius} C)", flush=True)
        elif mode == FULL and clock() - looked >= RECHECK:
            # A BMC that restarted comes back in the mode it likes.
            looked = clock()
            if read_mode() not in (FULL, None):
                print("the BMC left Full mode: again", flush=True)
                mode = None
                continue
        sleep(PERIOD)


def main():
    if sys.argv[1:] == ["release"]:
        if not set_mode(STANDARD):
            sys.exit("the case fans may still be at 100 %")
        print("released: case fans standard", flush=True)
        return
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    cards = Cards()
    print(f"watching {len(cards.cards)} cards: 100 % from {WARM} C, standard at {CALM} C", flush=True)
    watch(cards.hottest)


if __name__ == "__main__":
    main()
