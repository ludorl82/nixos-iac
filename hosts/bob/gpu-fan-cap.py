"""Keeps the card in bob's hot slot (65:00.0, an RTX 3050 6 GB) from throttling.
Run by gpu-fan-cap.service.

The fans of the 3060 that was here until 2026-12-26 hit the card below from
about 93 % (Ludo, 2026-12-24); the 3050 is held to the same limit. The driver has
no maximum fan speed: it only offers its own curve or a fixed speed. So the
card keeps its curve until the fans reach CAP, they are held at CAP while it is
hot, and it gets its curve back once it has cooled to BACK. Held fans no longer
follow the temperature, hence the last resort: from HOT, the card drops to LOW
watts until COOL.

What keeps it from getting there is the air of the case: the board only listens
to its own sensors and leaves the case fans slow, so they are sped up from WARM
and given back to the board at CALM.

`release` undoes all of it: also run by systemd after any stop, a kill included.
"""
import ctypes
import os
import signal
import subprocess
import sys
import time

BUS = b"00000000:65:00.0"
CAP, BACK = 90, 74              # percent, Celsius
HOT, COOL = 88, 82              # Celsius
WARM, CALM = 75, 65             # Celsius
CASE = 100                      # percent, all case fans together; 60 is not enough
WATTS, LOW = 40_000, 30_000     # milliwatts; 70 W by default, 20 W at least

nvml = ctypes.CDLL("/run/opengl-driver/lib/libnvidia-ml.so.1")
nvml.nvmlErrorString.restype = ctypes.c_char_p


def check(code, what):
    if code:
        raise RuntimeError(f"{what}: {nvml.nvmlErrorString(code).decode()}")


check(nvml.nvmlInit_v2(), "init")
card = ctypes.c_void_p()
check(nvml.nvmlDeviceGetHandleByPciBusId_v2(BUS, ctypes.byref(card)), "card")


def get(function, *args):
    value = ctypes.c_uint()
    check(function(card, *args, ctypes.byref(value)), function.__name__)
    return value.value


FANS = range(get(nvml.nvmlDeviceGetNumFans))


def temperature():
    return get(nvml.nvmlDeviceGetTemperature, 0)


def fan_speed():
    return max(get(nvml.nvmlDeviceGetFanSpeed_v2, fan) for fan in FANS)


def hold(percent):
    for fan in FANS:
        check(nvml.nvmlDeviceSetFanSpeed_v2(card, fan, percent), "hold fan")


def automatic():
    for fan in FANS:
        check(nvml.nvmlDeviceSetDefaultFanSpeed_v2(card, fan), "automatic fan")


def power(milliwatts):
    check(nvml.nvmlDeviceSetPowerManagementLimit(card, milliwatts), "power")


def bmc(*raw):
    """A Supermicro fan command. The BMC being busy must not stop the watch."""
    done = subprocess.run([os.environ["IPMITOOL"], "raw", *raw], capture_output=True, text=True, timeout=20)
    if done.returncode:
        print(f"BMC: {done.stderr.strip()}", flush=True)
    return done.returncode == 0


def case_duty(zone):
    """What the BMC says a zone runs at, in percent; None if it does not answer."""
    done = subprocess.run([os.environ["IPMITOOL"], "raw", "0x30", "0x70", "0x66", "0x00", zone],
                          capture_output=True, text=True, timeout=20)
    return int(done.stdout, 16) if done.returncode == 0 and done.stdout.strip() else None


def case_fast():
    # Full mode first: in the others the board overwrites the duty. It takes a
    # moment to apply, at 100 %, and would erase a duty sent at once: zone 0 ran
    # a whole load at 100 % that way (2026-12-24). So wait, then read it back;
    # on False the loop tries again.
    zones = ("0x00", "0x01")
    if not bmc("0x30", "0x45", "0x01", "0x01"):
        return False
    time.sleep(1)
    if not all([bmc("0x30", "0x70", "0x66", "0x01", zone, str(CASE)) for zone in zones]):
        return False
    time.sleep(1)
    duties = [case_duty(zone) for zone in zones]
    if duties != [CASE, CASE]:
        print(f"case fans at {duties}, not {CASE} %: again", flush=True)
        return False
    return True


def case_standard():
    return bmc("0x30", "0x45", "0x01", "0x00")


def release():
    # The lower power first: it must hold even if the fans refuse.
    power(LOW)
    automatic()
    case_standard()
    print("released: fans automatic, 30 W, case standard", flush=True)


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    held = low = fast = False
    # Persistence: without it the limits go when the last program leaves the
    # card, and the bench stops the chat server at every pass.
    check(nvml.nvmlDeviceSetPersistenceMode(card, 1), "persistence")
    automatic()
    power(WATTS)
    case_standard()
    print("watching: fans under 90 %, 40 W", flush=True)
    while True:
        celsius, percent = temperature(), fan_speed()
        # Not under BACK: fans just given back take seconds to slow down, and
        # would be taken again at once.
        if not held and percent >= CAP - 1 and celsius > BACK:
            hold(CAP)
            held = True
            print(f"fans held at {CAP} % ({celsius} C)", flush=True)
        elif held and celsius <= BACK:
            automatic()
            held = False
            print(f"fans automatic ({celsius} C)", flush=True)
        if not low and celsius >= HOT:
            power(LOW)
            low = True
            print(f"30 W ({celsius} C)", flush=True)
        elif low and celsius <= COOL:
            power(WATTS)
            low = False
            print(f"40 W ({celsius} C)", flush=True)
        if not fast and celsius >= WARM and case_fast():
            fast = True
            print(f"case fans at {CASE} % ({celsius} C)", flush=True)
        elif fast and celsius <= CALM and case_standard():
            fast = False
            print(f"case fans standard ({celsius} C)", flush=True)
        time.sleep(1)


if sys.argv[1:] == ["release"]:
    release()
else:
    main()
