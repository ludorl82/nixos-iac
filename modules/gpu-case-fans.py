"""Speeds up the case fans while a graphics card is hot (Supermicro X11). Run by
gpu-case-fans.service on bob and luna.

Whose cards: the host's own, through NVML; or, with GUESTS set (names of libvirt
guests), those passed through to them, which the host cannot see: nvidia-smi is
then run in each guest by its QEMU agent.

The board only listens to its own sensors: on bob, with three RTX 3060s at full load it
left the case fans at 1400-2300 rpm out of 5300 while the card on the M.2
adapter slowed itself down at 87 C (2026-12-28). So the hottest card decides:
the BMC goes to its Full mode at WARM, well before that, and back to Standard
at CALM. Nothing here touches the cards: no power cap, no fan setting.

Full mode only, no duty in between: the board wipes a duty sent while it is
still changing mode (2026-12-24), and 60 % was not enough then.

"Back to Standard" is the command in RESTORE when there is one: on luna,
`arcade-ctl --fans`, which keeps the fans at full speed in game mode.

`release` gives the fans back: also run by systemd after any stop, a kill
included.
"""
import base64
import ctypes
import json
import os
import signal
import subprocess
import sys
import time

WARM, CALM = 70, 58         # Celsius; the 3060s slow down at 87
PERIOD = 2                  # seconds between two readings of the host's cards
GUEST_PERIOD = 10           # the same, in guests: a process in each, every time
BLIND = 6                   # readings missed in a row before a guest counts as hot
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
    restore = os.environ.get("RESTORE")
    if mode == STANDARD and restore:
        try:
            done = subprocess.run(restore.split(), capture_output=True, text=True, timeout=60)
        except subprocess.TimeoutExpired:
            print("RESTORE: no answer in 60 s", flush=True)
            return False
        if done.returncode:
            print(f"RESTORE: {done.stderr.strip()}", flush=True)
        return done.returncode == 0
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


class Guests:
    """The temperatures of the cards passed through to libvirt guests."""

    def __init__(self, names):
        self.names, self.missed = names, dict.fromkeys(names, 0)

    def virsh(self, *args):
        return subprocess.run([os.environ["VIRSH"], "-c", "qemu:///system", *args],
                              capture_output=True, text=True, timeout=20)

    def agent(self, name, execute, **arguments):
        done = self.virsh("qemu-agent-command", name, json.dumps({"execute": execute, "arguments": arguments}))
        if done.returncode:
            raise RuntimeError(done.stderr.strip())
        return json.loads(done.stdout)["return"]

    def read(self, name):
        pid = self.agent(name, "guest-exec", path="/run/current-system/sw/bin/nvidia-smi",
                         arg=["--query-gpu=temperature.gpu", "--format=csv,noheader"],
                         **{"capture-output": True})["pid"]
        for _ in range(25):
            answer = self.agent(name, "guest-exec-status", pid=pid)
            if answer["exited"]:
                return max(int(line) for line in base64.b64decode(answer.get("out-data", "")).split())
            time.sleep(0.2)
        raise RuntimeError("nvidia-smi: no answer in 5 s")

    def hottest(self):
        readings = [0]          # every guest off: cool
        for name in self.names:
            try:
                if self.virsh("domstate", name).stdout.strip() != "running":
                    self.missed[name] = 0
                    continue
                readings.append(self.read(name))
                self.missed[name] = 0
            except (RuntimeError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
                # A guest that boots does not answer yet. One that stays silent
                # may be hot: better loud than slowed down.
                self.missed[name] += 1
                if self.missed[name] == BLIND:
                    print(f"{name}: temperature unreadable, taken as hot ({error})", flush=True)
                # Before that, neither hot nor cool: the fans stay as they are.
                readings.append(WARM if self.missed[name] >= BLIND else CALM + 1)
        return max(readings)


def watch(hottest, sleep=time.sleep, clock=time.monotonic, period=PERIOD):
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
        sleep(period)


def main():
    if sys.argv[1:] == ["release"]:
        if not set_mode(STANDARD):
            sys.exit("the case fans may still be at 100 %")
        print("released: case fans standard", flush=True)
        return
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    names = os.environ.get("GUESTS", "").split()
    cards = Guests(names) if names else Cards()
    print(f"watching {'the cards of ' + ', '.join(names) if names else f'{len(cards.cards)} cards'}: "
          f"100 % from {WARM} C, standard at {CALM} C", flush=True)
    watch(cards.hottest, period=GUEST_PERIOD if names else PERIOD)


if __name__ == "__main__":
    main()
