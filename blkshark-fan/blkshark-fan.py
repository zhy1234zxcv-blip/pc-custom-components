#!/usr/bin/env python3
"""
blkshark-fan.py -- a small, quiet, automatic controller for the BRB02 cooler.

WHY THIS EXISTS
    The official Black Shark app only pushes a fan speed while its "cooler"
    page is open.  At every boot it therefore does nothing, and the fan sits at
    whatever it was left on until the user clicks into that page and hits
    "save".  This program owns the curve itself, so that never happens: it runs
    from logon, reads the temperature, and drives the cooler directly.

    It is deliberately NOT a copy of the app's curve.  The app's model is
    "CPU or GPU, whichever is hotter, mapped through a user curve".  This one
    is built around what actually matters here -- staying quiet:

      * the cooler ASSISTS the laptop's own fans; it is not the primary cooler
      * below 76 C it sits at the floor speed and does nothing at all
      * 76..96 C is one straight ramp, and 96 C and up is full speed
      * speed changes are rate-limited, because a fan that keeps changing
        speed is more annoying than one that runs a little faster

    Measured on this unit 2026-10-07:
        floor 1200 rpm   (asked 1400/1100/800/500/200 -- all settle on 1200)
        ceiling 4350 rpm (asked 4500, stops at 4350)
        "70%" per the user = 3150 rpm, and that is where it gets audible.
        The ramp crosses 3150 at about 88.4 C.

WIRE PROTOCOL (reverse-engineered, documented in H-table/sharkcool)
    Frame:  A5 [cmd] [len] [payload]  -- 64 bytes, no checksum
    Write:  A5 09 24 00 00 [mode] [rpm u16le] [tail]
    Read :  A5 07 06 [rpm u16le] [f2 u16le]    heartbeat, ~2 Hz
    Only SetCoolingConfig is ever sent.  No firmware command, ever.

WHERE THE TEMPERATURE COMES FROM  (2026-10-07)
    It used to come from the PDH counter
    "\\Thermal Zone Information(*)\\High Precision Temperature".
    It now comes from the laptop's own embedded controller instead, through
    uniwill_ec.py -- the SAME number the laptop's EC uses to run its own fan
    curve, so the two of us are not disagreeing about how hot the machine is.
    The PDH counter is still there and still used whenever the EC cannot be
    read, because the EC needs administrator and PDH does not.

COORDINATION WITH THE LAPTOP'S OWN FANS  (2026-10-07)
    The cooler is an ASSISTANT.  It used to know only "how hot", never "how
    hard the laptop is already trying".  Now it reads the laptop's own fan
    duty as well, and when the EC is driving its own fans hard -- i.e. the
    machine is in a state the EC itself considers serious -- the cooler takes
    on more of the work instead of waiting for the temperature to climb.

    !!! THIS TERM ONLY EVER ADDS SPEED.  IT NEVER SUBTRACTS. !!!
    Backing the cooler off because the laptop's fan looks busy would be a
    fragile coupling: the cooler is what feeds the laptop's intakes, so the
    moment it slowed down the laptop would have to catch up, and if the cooler
    stalled or dropped off the USB bus the temperature would jump with nothing
    ready.  So the laptop's state may raise the cooler's target and never
    lower it.

    This is the one place the cooler may cross its own noise line for a
    reason OTHER than temperature -- and deliberately so.  If the laptop's
    fans are already being driven hard then the laptop itself is already
    loud, so the cooler becoming audible as well costs almost nothing
    perceptually.  That is the "match the room" idea: stay quiet when the
    laptop is quiet, and help properly when the laptop is struggling.

    !! THE THRESHOLDS BELOW ARE PROVISIONAL !!
    Measured 2026-10-07, idle: the EC cruised at duty 142..156 while the CPU
    sat at 74..77 C, and duty tracked temperature almost perfectly.  That is
    NOT enough to place the thresholds -- it only proves the value moves.  So
    they are set just above the observed idle band, which means this term
    stays out of the way until the machine genuinely works.  Every cycle logs
    the raw duty, so after a few days of real use -- especially under load,
    and across the laptop's own power modes, where the EC curve itself
    changes -- these can be re-fitted from the log instead of guessed.
    Set ASSIST_MAX = 0 to switch the whole term off.

HAZARD NOTE
    The cooler belongs to the user's hardware.  This program only ever sends
    the same config command the vendor app sends constantly.  If it is killed
    the device simply keeps its last setting, and the vendor app can take over
    again at any time.
"""

import ctypes
import ctypes.wintypes as wt
import json
import os
import subprocess
import sys
import threading
import time

try:
    import hid
except ImportError:
    sys.stderr.write("hidapi missing -- run:  python -m pip install hidapi\n")
    sys.exit(2)

# The laptop's own EC (temperature + fan rpm + fan duty).  Optional on purpose:
# reading it needs administrator, and the cooler must keep working without it.
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
try:
    import uniwill_ec
except ImportError:
    uniwill_ec = None

# ---------------------------------------------------------------- settings --
VID, PID = 0xE2B7, 0x7001
MODE_ID  = 0x04                  # the id the vendor capture used

FLOOR_RPM   = 1200               # measured: the slowest it will actually HOLD.
                                 # Measured 2026-10-07 by asking for 1400/1100/
                                 # 800/500/200 and reading the heartbeats --
                                 # everything at or under 1100 settles on 1200.
                                 # Asking for 0 is different: that STOPS the fan,
                                 # which we never do -- the user wants the cooler
                                 # always turning, because it also pulls air over
                                 # the laptop's own intakes.  This floor is the
                                 # "keep it running" setting they asked for.
NOISY_RPM   = 3150               # the user's "70% of 4500" -- audible above here
MAX_RPM     = 4350               # measured ceiling (asked 4500, stops at 4350)

# ---- one-shot boost ("强冷"), driven from the tray menu --------------------
# The owner's own scale is rpm/4500: they called 3150 "70%", and 3150 is 70%
# of 4500.  So 85% on that same scale is 3825 rpm -- comfortably under this
# unit's 4350 ceiling, and above the noise line by design: a boost is meant
# to be heard.
#
# It is a FLOOR, never a cap.  If the temperature curve already wants more
# (the machine is genuinely hot), boost must not pull the fan back down.
BOOST_FRACTION = 0.85
BOOST_RPM      = int(4500 * BOOST_FRACTION)      # 3825
BOOST_SECONDS  = 60

# ---- GPU / CPU heat markers (log only, they change no fan behaviour) ------
# These say "this chip is working hard", NOT "this chip is in danger".  The
# danger signal is the nvidia-smi throttle probe below -- it reports what the
# driver actually decided, so nothing here needs to guess.
#
# !!! the first version used 85 / 95 and never fired once !!!
# Measured 2026-11-17 over a whole gaming session: GPU peaked at 84 C and the
# CPU sat pinned at 87 C.  Both were BELOW the markers, so the feature was
# silent exactly when it should have been talking -- which is how a monitor
# ends up switched off and forgotten.  Set at the level this machine actually
# reaches while gaming instead; when the cooler is doing its job, 80/85 IS
# the working band.
#
# These two numbers are the whole tuning surface.  Raise them if the log gets
# chatty; lower them if it goes quiet again.
GPU_HOT_C  = 80      # gaming band on this machine: 81..84
CPU_HOT_C  = 85      # gaming band on this machine: 87
THROTTLE_MIN_GPU = 80   # do not even ask nvidia-smi below this
THROTTLE_PROBE_S = 30.0 # at most one nvidia-smi launch per 30 s

# ---- the curve: two points, one straight line ------------------------------
# Set by the owner 2026-10-07, then re-tuned the same day after the first
# version was measured.
#
# The old four-point curve (62/75/88/95 with a flat hold at the noisy line)
# was built when 75 C was assumed to mean "getting warm".  It does not: this
# machine idles at 73..77 C, so that curve parked the cooler ON the owner's
# noise line all day long.
#
# FIRST ATTEMPT -- RAMP_FROM 80, i.e. floor speed right across the idle band.
# It worked, and it cost more than expected: with the cooler dropped to 1200
# the laptop's OWN fans had to take over, going from ~3300 to ~4500 rpm and
# pushing the CPU from 74..77 C up to 78..80 C.  So the 3180 rpm the cooler
# used to sit at was not idle noise -- it was carrying roughly 1000 rpm of
# work on the laptop's behalf.
#
# SECOND ATTEMPT -- the owner picked the middle ground: let the cooler keep a
# low speed at idle rather than dropping to the floor, so the work is shared.
# RAMP_FROM 76 does that.  Checked before applying: the resulting slope is
# (4350-1200)/(96-76) = 157 rpm per degree, and the machine's thermal
# sensitivity measured ~660 rpm per degree (2000 rpm of cooler bought about
# 3 C), so the loop gain is about 0.24 -- comfortably below 1, meaning this
# settles instead of hunting.  Expected resting point ~78 C at ~1560 rpm.
#
# (The two numbers first given could not both be endpoints -- "0..100 by
# 100 C" and "100% from 96 C" contradict each other, since nothing above 96
# would ever be reached.  FULL_AT 96 keeps the part that matters.)
RAMP_FROM   = 76.0               # below this: floor speed
FULL_AT     = 96.0               # at and above this: full speed

# From here a big jump no longer has to wait for sustained heat -- see the
# SPIKE_TICKS filter further down.  Kept separately from FULL_AT so the
# "hurry up" band still starts before the top, not at it.
EMERGENCY_FROM = 88.0

INTERVAL_S  = 2.0                # control period
CONNECT_RETRY_S = 10.0           # how often to look for the cooler when absent
# Asymmetric on purpose: coming up should be quick enough to matter, going down
# should be slow, because a fan that keeps changing speed is more irritating
# than one that sits a little high.
MAX_UP      = 400                # rpm per period when speeding up
MAX_DOWN    = 150                # rpm per period when slowing down
SPIKE_TICKS = 2                  # periods of sustained heat before a big jump
HYST_DEG    = 2.0                # temperature hysteresis when coming down

# ---- anti-hunting (2026-10-07) ---------------------------------------------
# The fan was surging, and it was this program's own doing.
#
# This machine idles at 73..77 C, which is exactly where curve() is steepest:
# 62..75 C spans 1200..3150 rpm, i.e. 150 rpm per degree.  Read through the
# EC, the temperature arrives as whole degrees, so ordinary +/-1.5 C jitter
# becomes +/-225 rpm of target -- heard as the fan speeding up and slowing
# down every few seconds.  Measured 2026-10-07: 73/74/75/76 C on consecutive
# 3.5 s cycles, target 2850/3000/3150/3150.
#
# Two fixes, because either alone leaves a hole:
#   TEMP_EMA_ALPHA  smooths the sensor before the curve, so the steep gain
#                   stops multiplying noise.  This is the one that matters.
#   TARGET_DEADBAND ignores moves too small to hear, so a slow drift steps
#                   instead of sliding continuously.
#
# The EMERGENCY test deliberately keeps using the RAW temperature: smoothing
# exists to ignore noise, not to delay a real spike.
TEMP_EMA_ALPHA  = 0.35           # 0<alpha<=1; smaller = smoother and slower
TARGET_DEADBAND = 120            # rpm; ignore target moves smaller than this

# ---- coordination with the laptop's own cooling (see the header) -----------
# The laptop's fan duty is the EC's own *decision*, on a 0..255 scale.  Duty
# at/below EC_PWM_LOW means "not straining"; at/above EC_PWM_HIGH means
# "clearly straining".  Set just above the observed idle band (142..156) on
# purpose, so this term is inert during ordinary use and only speaks up when
# the machine is actually working.  See the header: PROVISIONAL.
EC_PWM_LOW  = 170                # duty at/below which the laptop is not straining
EC_PWM_HIGH = 240                # duty at/above which it is clearly straining
ASSIST_MAX  = 500                # rpm this term can add at most (0 = disabled)

# ---- laptop EC -------------------------------------------------------------
EC_ENABLE       = True           # read the laptop's EC at all
# How often to pay for a full 8-register EC sample.  This is the expensive
# part of a cycle: every register is its own out-of-process WMI round trip,
# and the whole controller measured 0.83% of one core at a 2 s interval --
# against 0.02% for the earlier PDH-only version, a 40x rise.  Raising this
# trades response speed for CPU: between samples the previous reading is
# reused, and the temperature is EMA-smoothed anyway, so 4..6 s costs very
# little in behaviour.  It defaults to the control period, i.e. every cycle.
EC_INTERVAL_S   = 2.0

DRY_RUN     = False              # set by --dry-run: decide and log, send nothing
RUN_SECONDS = 0                  # set by --seconds N: exit after N s (0 = forever)

LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'blkshark-fan.log')

# The tray indicator (blkshark-tray.py) is a SEPARATE, unprivileged process:
# this one runs elevated under Task Scheduler, and a tray icon must live in
# the user's own session.  So they talk through this one small file rather
# than through pipes, sockets or COM -- anything that would need the two to
# share a security context.  Rewritten every control cycle (~2 s).
STATUS = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                      'blkshark-fan.status.json')

# The boost request, same idea as blkshark-fan.log/status: a plain file, so
# the unprivileged tray can ask the elevated controller for something without
# the two needing to share a security context.  Content is one number -- the
# epoch second the boost ends.
BOOST_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                          'blkshark-fan.boost')

# !!! the log must not grow without bound !!!
# Measured 2026-10-29: a sample line every ~3.5 s plus the occasional failure
# line is about 3.6 MB/day, and the file had already reached 26.7 MB with no
# rotation at all.  Once LOG is bigger than this, it is renamed to
# blkshark-fan.log.1 (replacing any previous .1), so the on-disk cost stays
# bounded at roughly 2 x LOG_MAX_BYTES.  The size check runs at most once a
# minute: doing it per line would stat the file ~17 times a minute for nothing.
# ---- quiet mode (linked to the laptop's power mode) ----------------------
# A flag file written by mode-sync.ps1 while the machine is in office/balanced
# mode.  It clamps the curve's demand so the cooler stays quiet; a manual boost
# (the tray's 强冷 button) still wins, and genuine heat above QUIET_OVERRIDE_C
# ignores the clamp entirely.
QUIET_FILE = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'blkshark-fan.quiet')
QUIET_CAP = 1200            # rpm ceiling while quiet
QUIET_OVERRIDE_C = 90.0     # at/above this raw temperature the clamp is ignored

LOG_MAX_BYTES = 5 * 1024 * 1024

# A marker file that means "the owner switched this off".  See the desktop
# switch, 黑鲨散热器控制器.bat.
#
# WHY A FILE AND NOT "disable the task": measured 2026-10-07, starting and
# stopping the task both work without administrator, but DISABLING it does
# not -- Disable-ScheduledTask and schtasks /Change /DISABLE are both
# refused, so the 5-minute keep-alive trigger cannot be switched off from an
# unelevated launcher, and it would drag the controller straight back.  This
# marker is the way round that: the task stays enabled, the keep-alive still
# fires, and every time it does this program exits immediately without
# touching the cooler.  The switch therefore stays a plain double-click with
# no UAC prompt.
#
# Deliberately persistent: switching off means off, including after a
# reboot, until the switch is clicked again.
STOP_FLAG = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                         'blkshark-fan.off')


_log_next_size_check = 0.0


def log(msg):
    global _log_next_size_check
    # The date is here on purpose.  The log used to carry only HH:MM:SS, which
    # made a multi-day file impossible to read backwards: 13:17 appears once a
    # day and nothing told them apart.  A whole analysis was botched that way.
    line = time.strftime('%Y-%m-%d %H:%M:%S') + '  ' + msg
    print(line, flush=True)

    # ---- rotation (see LOG_MAX_BYTES) ------------------------------------
    # Done here rather than in the main loop so every writer -- the loop, the
    # startup lines, the exception handler -- goes through the same check.
    now = time.time()
    if now >= _log_next_size_check:
        _log_next_size_check = now + 60
        try:
            if os.path.getsize(LOG) > LOG_MAX_BYTES:
                # os.replace overwrites an existing .1, so the old rotated
                # file is reclaimed instead of accumulating .1/.2/.3...
                os.replace(LOG, LOG + '.1')
        except OSError:
            pass                 # file busy or missing: try again next minute

    try:
        with open(LOG, 'a', encoding='ascii', errors='replace') as f:
            f.write(line + '\n')
    except Exception:
        pass


def write_status(**kw):
    """Publish one snapshot of state for the tray indicator.

    Written to a temporary file and swapped in atomically, because the tray
    polls this on its own schedule and must never catch it half-written.
    Every failure is swallowed: an unreadable indicator is a nuisance, but it
    must never be a reason to stop driving the fan.

    Keys the tray understands:
        state   'ok' | 'degraded' | 'lost' | 'absent'
        rpm     commanded rpm          actual  device-reported rpm (or None)
        temp    smoothed temperature   raw     the instant reading
        src     'EC' or 'PDH'          pwm     laptop fan duty
    """
    payload = dict(kw)
    payload['ts'] = time.time()
    payload['pid'] = os.getpid()
    tmp = STATUS + '.tmp'
    try:
        with open(tmp, 'w', encoding='utf-8') as f:
            json.dump(payload, f)
        os.replace(tmp, STATUS)      # atomic: readers see old or new, never half
    except Exception:
        pass


def read_boost():
    """-> (active, seconds_left) for the tray's 强冷 button.

    The tray writes an expiry time; this process only reads it, and deletes
    the file once it has passed.  Deleting HERE rather than in the tray is
    deliberate: the boost then ends on time even if the tray was closed,
    killed, or never started.  The fan is the thing that must not get stuck.

    A half-written or garbage file reads as "no boost" -- refusing to boost
    is always the safe failure.
    """
    try:
        with open(BOOST_FILE, 'r', encoding='ascii') as f:
            until = float((f.read() or '0').strip())
    except (OSError, ValueError):
        return False, 0.0
    left = until - time.time()
    if left <= 0:
        try:
            os.remove(BOOST_FILE)
        except OSError:
            pass
        return False, 0.0
    return True, left


# ------------------------------------------------------- throttle watching ---
UNKNOWN = 'unknown'      # the probe could not be answered; change nothing


def read_quiet():
    """True while mode-sync.ps1 says the laptop is in a quiet power mode."""
    try:
        return os.path.exists(QUIET_FILE)
    except Exception:
        return False


def probe_gpu_throttle():
    """-> 'hw thermal' / 'sw thermal' / None (clear) / UNKNOWN (no answer).

    nvidia-smi rather than NVML bindings: NVML would be a new dependency for
    something that only writes a log tag.  The cost is one process per probe,
    which the watchdog below caps at one per 30 s, and only while the GPU is
    actually warm.
    """
    try:
        r = subprocess.run(
            ['nvidia-smi',
             '--query-gpu=clocks_event_reasons.active,'
             'clocks_event_reasons.hw_thermal_slowdown,'
             'clocks_event_reasons.sw_thermal_slowdown',
             '--format=csv,noheader'],
            capture_output=True, text=True, timeout=5,
            creationflags=0x08000000)          # CREATE_NO_WINDOW
        if r.returncode != 0 or not r.stdout.strip():
            return UNKNOWN
    except Exception:
        return UNKNOWN

    parts = [p.strip().lower() for p in r.stdout.strip().split(',')]
    if len(parts) < 3:
        return UNKNOWN
    if parts[1] != 'not active':
        return 'hw thermal'
    if parts[2] != 'not active':
        return 'sw thermal'
    return None


class ThrottleWatch(threading.Thread):
    """Asks nvidia-smi about throttling, off the control loop.

    The control loop runs on a ~2 s period and must never block.  nvidia-smi
    is a separate process: usually ~60 ms, but it can take seconds when the
    machine is busy -- and a busy machine is exactly when this probe fires.
    Blocking the loop there would delay a fan write, which is the one thing
    this program exists to avoid.  So the probe lives in this thread and the
    loop only ever reads `self.throttled`.

    !!! CPU throttling is deliberately NOT probed !!!
    Windows exposes no cheap equivalent, and the EC reports temperature, not
    throttle state.  `[CPU HOT]` in the log stands in for it: on a Ryzen,
    sitting at Tjmax is what throttling looks like from the outside.  Calling
    it anything stronger than that would be inventing data.
    """

    def __init__(self):
        super().__init__(daemon=True)
        self.gpu_c = None            # handed over by the control loop
        self.throttled = None        # None = clear, str = reason, UNKNOWN
        self._last = 0.0
        self._stop = threading.Event()

    def sample(self, gpu_c):
        self.gpu_c = gpu_c

    def stop(self):
        self._stop.set()

    def run(self):
        while not self._stop.is_set():
            try:
                g, now = self.gpu_c, time.time()
                if (g is not None and g >= THROTTLE_MIN_GPU
                        and now - self._last >= THROTTLE_PROBE_S):
                    self._last = now
                    self._update(probe_gpu_throttle())
            except Exception:
                pass                 # a log tag is never worth a crash
            self._stop.wait(5.0)

    def _update(self, reason):
        if reason == UNKNOWN or reason == self.throttled:
            return
        was, self.throttled = self.throttled, reason
        # Only transitions get a line -- repeating "still not throttling"
        # every 30 s would bury the control log.
        if reason:
            log('GPU IS THROTTLING (%s) -- the cooler may need more headroom' % reason)
        elif was:
            log('GPU throttling cleared')


# ------------------------------------------------------------ temperature ----
# The ACPI thermal zone, via the performance counter
#   \Thermal Zone Information(*)\High Precision Temperature   (tenths of K)
# MSAcpi_ThermalZoneTemperature returns nothing on this AMD machine, but this
# counter does, and it was verified to track load: 77 C idle -> 89 C under an
# 8-thread load -> back down when the load stopped.
#
# PDH is used directly rather than shelling out to PowerShell, because
# spawning a process every couple of seconds is exactly the disease the
# official app suffers from (it spawns one every 1.2 s, forever).

PDH = ctypes.WinDLL('pdh')
PDH.PdhCloseQuery.argtypes = [wt.HANDLE]
PDH.PdhCloseQuery.restype = wt.LONG

PDH_FMT_DOUBLE = 0x00000200
PDH_MORE_DATA  = 0x800007D2

class PDH_FMT_COUNTERVALUE(ctypes.Structure):
    _fields_ = [('CStatus', wt.DWORD), ('doubleValue', ctypes.c_double)]


class ThermalReader:
    COUNTER = r'\Thermal Zone Information(*)\High Precision Temperature'

    def __init__(self):
        self.query = wt.HANDLE()
        self.counters = []
        # !!! every failure below MUST free the query first !!!
        # PdhOpenQueryW hands back a kernel handle, and ctypes does not own
        # native handles, so nothing closes it when the object is collected.
        # The old version opened the query and THEN raised on the next step
        # (bad wildcard path, or no counters), leaking that handle.  That
        # matters because construction is what the main loop retries whenever
        # read() starts failing -- a persistent fault would leak one handle
        # per cycle, which is the one path in this program that could actually
        # grow without bound.  Found 2026-11-16.
        try:
            if PDH.PdhOpenQueryW(None, 0, ctypes.byref(self.query)) != 0:
                raise OSError('PdhOpenQuery failed')
            # expand the wildcard to one path per thermal zone
            size = wt.DWORD(0)
            rc = PDH.PdhExpandWildCardPathW(None, self.COUNTER, None, ctypes.byref(size), 0)
            buf = ctypes.create_unicode_buffer(size.value)
            rc = PDH.PdhExpandWildCardPathW(None, self.COUNTER, buf, ctypes.byref(size), 0)
            if rc != 0:
                raise OSError('PdhExpandWildCardPath failed 0x%X' % rc)
            paths = buf[:size.value].split('\0')
            for p in paths:
                if not p:
                    continue
                h = wt.HANDLE()
                if PDH.PdhAddCounterW(self.query, p, 0, ctypes.byref(h)) == 0:
                    self.counters.append((p, h))
            if not self.counters:
                raise OSError('no thermal zone counters')
            PDH.PdhCollectQueryData(self.query)          # prime
        except BaseException:
            self.close()
            raise

    def close(self):
        """Release the PDH query.  Safe to call more than once."""
        q = getattr(self, 'query', None)
        if q:
            try:
                PDH.PdhCloseQuery(q)
            except Exception:
                pass                 # shutdown ordering: better silent than loud
            self.query = wt.HANDLE()

    def __del__(self):
        # A backstop, not the plan -- callers close explicitly.  Without it a
        # reader that is dropped without close() leaks until process exit.
        try:
            self.close()
        except Exception:
            pass

    def read(self):
        """Return the hottest zone in degrees C, or None."""
        if PDH.PdhCollectQueryData(self.query) != 0:
            return None
        best = None
        for _, h in self.counters:
            v = PDH_FMT_COUNTERVALUE()
            if PDH.PdhGetFormattedCounterValue(h, PDH_FMT_DOUBLE, None,
                                               ctypes.byref(v)) != 0:
                continue
            if v.CStatus != 0:
                continue
            c = v.doubleValue / 10.0 - 273.15            # tenths of K -> C
            if 0 < c < 130 and (best is None or c > best):
                best = c
        return best


# -------------------------------------------------------------- cooler -------
class Cooler:
    def __init__(self):
        # !!! Pass VID and PID to enumerate, do NOT filter afterwards !!!
        # An unfiltered hid.enumerate() walks EVERY HID device on the machine
        # and measured 100 ms here (27 devices, most of them keyboard/mouse).
        # With the ids supplied, hidapi filters inside and it takes 9 ms --
        # 11x faster.  That matters because when the cooler is away (the laptop
        # gets carried around without it) this is the only thing the program
        # does, once every CONNECT_RETRY_S, forever.
        cands = hid.enumerate(VID, PID)
        if not cands:
            raise OSError('cooler not found (is it plugged in?)')
        self.dev = hid.device()
        self.dev.open_path(cands[0]['path'])

    def frame(self, rpm):
        f = bytes([0xA5, 0x09, 0x24, 0x00, 0x00, MODE_ID,
                   rpm & 0xFF, (rpm >> 8) & 0xFF, 0xB1])
        return bytes([0x00]) + f + bytes(64 - len(f))

    def set_rpm(self, rpm):
        # !!! hidapi does NOT raise when a write fails -- it RETURNS -1 !!!
        # Measured 2026-10-09 against this exact cooler: with the device away,
        # write() came back as -1 and nothing was thrown, so every caller read
        # the write as a success.  That is why "write failed" never once
        # appeared in the log even while the cooler was unreachable, and why
        # the fan could sit at 0 rpm while the controller believed it had just
        # commanded 2800.  Raise explicitly so the retry path really runs.
        n = self.dev.write(self.frame(rpm))
        if n is None or n < 0:
            raise OSError('hidapi write failed (returned %r)' % (n,))
        return n

    def last_rpm(self, wait_s=0.5):
        """Return the NEWEST heartbeat rpm, or None.

        Drain the queue first.  The HID read buffer can hold several reports
        from seconds ago, and reporting a stale one makes it look like the fan
        is ignoring us when it is really doing exactly what it was told --
        that is what the first test run looked like.
        """
        # !!! Do NOT try to drain with timeout 0 !!!
        # In this hidapi binding a timeout of 0 means "wait forever", not
        # "do not wait" -- draining that way both blocked for seconds and ate
        # the fresh reports.  Reading for a window and keeping the LAST frame
        # seen gives the newest value without needing to know the queue depth.
        #
        # !!! A SINGLE FAILED READ IS NOT A FAILED DEVICE !!!
        # Measured 2026-10-09: the cooler's read endpoint started returning
        # OSError('read error') INTERMITTENTLY -- a fresh process could still
        # read rpm 3180 from it, but this function raised on the first bad read,
        # abandoned the whole window, and the controller concluded the fan was
        # dead.  It then reconnected on every 3rd cycle, which only churned the
        # handle.  So: swallow individual errors, and only propagate if EVERY
        # read in the window failed -- that really does mean the handle is gone.
        t0, latest = time.time(), None
        errs, reads = 0, 0
        # !!! cap the reads !!!
        # When the handle is bad this read() raises INSTANTLY instead of
        # waiting out its timeout, so the window spun 149,458 times in half a
        # second (measured 2026-10-09) -- pointless CPU and a log line that
        # looks like nonsense.  A bad handle is obvious within a few reads.
        MAX_READS = 40
        while time.time() - t0 < wait_s and reads < MAX_READS:
            reads += 1
            try:
                d = self.dev.read(64, 120)
            except Exception:
                errs += 1
                if errs >= 8:          # a persistently broken handle: give up now
                    break
                continue
            if d:
                r = bytes(d)
                if len(r) >= 6 and r[0] == 0xA5 and r[1] == 0x07 and r[2] == 0x06:
                    latest = r[3] | (r[4] << 8)
        if latest is None and errs >= 8:
            raise OSError('handle is dead (%d errors in %d reads)' % (errs, reads))
        return latest

    def close(self):
        try:
            self.dev.close()
        except Exception:
            pass


class DryCooler:
    """Stand-in for the cooler under --dry-run.  Writes nothing.

    Exists so the decision path -- EC read, curve, assist, rate limits -- can
    be exercised and watched WITHOUT touching the hardware, and without
    fighting the instance already holding the HID device open.  It answers
    last_rpm() with None, which is exactly what an unanswered heartbeat looks
    like, so nothing downstream mistakes it for real feedback.
    """

    def set_rpm(self, rpm):
        log('  [dry-run] would send %d rpm' % rpm)
        return 0

    def last_rpm(self, wait_s=0.5):
        return None

    def close(self):
        pass


# ----------------------------------------------------------------- curve -----
def curve(temp):
    """Temperature -> target rpm.  Two points, one straight line.

        below 76 C   : floor speed
        76 .. 96 C   : straight ramp, floor -> full
        96 C and up  : full speed

    RAMP_FROM sits just under this machine's idle band (73..77 C) so the
    cooler keeps a low speed at rest instead of dropping to the floor -- the
    laptop's own fans had to make up the difference when it did, and they are
    not quieter.  Expected resting point is about 78 C at about 1560 rpm.

    The ramp crosses NOISY_RPM (the owner's "70% is audible") at about
    88.4 C, so through ordinary use the cooler stays under that line and only
    gets loud once the machine is genuinely hot.
    """
    if temp is None:
        return None
    if temp <= RAMP_FROM:
        return FLOOR_RPM
    if temp >= FULL_AT:
        return MAX_RPM
    f = (temp - RAMP_FROM) / (FULL_AT - RAMP_FROM)
    return int(FLOOR_RPM + f * (MAX_RPM - FLOOR_RPM))


def laptop_assist(pwm):
    """Extra rpm to add because the LAPTOP'S OWN fans are working hard.

    Returns 0 (never negative) so this can only ever raise the target -- see
    the header for why subtracting would be the fragile design.

    `pwm` is the EC's fan duty, 0..255, or None if it could not be read.
    """
    if not pwm or ASSIST_MAX <= 0:
        return 0
    f = (pwm - EC_PWM_LOW) / float(EC_PWM_HIGH - EC_PWM_LOW)
    if f <= 0:
        return 0
    if f > 1:
        f = 1
    return int(f * ASSIST_MAX)


# ------------------------------------------------------------------ main -----
def lower_priority():
    """
    Run below normal priority.

    The point is not that this program is heavy -- it measured 297 ms of CPU
    across a whole minute, i.e. 0.021% of one core, because it spends almost
    all its time blocked waiting for a HID report.  The point is that during a
    game the CPU belongs to the game, and a controller that merely ASSISTS the
    cooling has no business competing for a timeslice.  Below-normal costs
    nothing here and removes the question entirely.
    """
    try:
        # !!! restype MUST be declared !!!
        # win32 HANDLEs are pointer-sized.  ctypes defaults every return value
        # to a C int, so GetCurrentProcess() hands back a 32-bit TRUNCATED
        # handle and SetPriorityClass silently fails on it.  Measured
        # 2026-10-07: the first version logged "could not be lowered" for
        # exactly this reason.
        BELOW_NORMAL_PRIORITY_CLASS = 0x00004000
        k32 = ctypes.WinDLL('kernel32', use_last_error=True)
        k32.GetCurrentProcess.restype = wt.HANDLE
        k32.SetPriorityClass.argtypes = [wt.HANDLE, wt.DWORD]
        k32.SetPriorityClass.restype = wt.BOOL
        h = k32.GetCurrentProcess()
        if k32.SetPriorityClass(h, BELOW_NORMAL_PRIORITY_CLASS):
            log('priority: below normal')
        else:
            log('priority: could not be lowered (err %d) -- continuing anyway'
                % ctypes.get_last_error())
    except Exception as e:
        log('priority: %s' % e)


def official_app_running():
    """Is the vendor app up?  If so it will push its own config and we will
    push ours, and the fan will oscillate between the two."""
    try:
        out = subprocess.run(
            ['tasklist', '/FI', 'IMAGENAME eq BlackSharkEquipmentBox.exe', '/NH'],
            capture_output=True, text=True, timeout=10)
        return 'BlackSharkEquipmentBox' in (out.stdout or '')
    except Exception:
        return False


def main():
    # !!! checked BEFORE anything else, and deliberately silent !!!
    # The switch's "off" state is this file existing.  The task keeps its
    # 5-minute keep-alive trigger (which cannot be disabled without
    # administrator), so this runs often -- and stays a no-op every time.
    # It does not log: a line every five minutes would be pure noise, and
    # the marker's own name is the whole explanation.
    if os.path.exists(STOP_FLAG):
        return 0

    log('=== blkshark-fan start ===')
    lower_priority()
    if official_app_running():
        log('NOTE: the Black Shark app is running. It only applies its fan')
        log('      setting while its cooler page is open, but if you open that')
        log('      page the two of us will take turns writing -- expect the fan')
        log('      to move about. Close it and this controller owns the fan.')

    # !!! bind the temperature sources LAZILY !!!
    # Measured 2026-10-29: with no cooler plugged in, this program used to
    # initialise the PDH query AND bind the laptop EC (WMI / win32com) at
    # startup, even though both are only needed once a fan is actually being
    # controlled.  The laptop is often carried around without the cooler, so
    # the idle path should cost nothing beyond the device probe.  Binding on
    # the first successful connect keeps the absent path free of that work.
    th = None
    ec = None

    def ensure_sensors():
        """Create the temperature sources the first time a fan needs them.

        Returns True if at least one source is available.
        """
        nonlocal th, ec
        if th is None:
            try:
                th = ThermalReader()
                log('thermal zones: %d' % len(th.counters))
            except Exception as e:
                th = None
                log('note: PDH temperature unavailable (%s) -- the EC will '
                    'have to carry it alone' % e)
        if ec is None and EC_ENABLE and uniwill_ec is not None:
            try:
                ec = uniwill_ec.UniwillEc()
                log('laptop EC: bound %s' % ec.instance)
            except Exception as e:
                ec = None
                log('laptop EC unavailable: %s' % e)
                log('  -> temperature will come from PDH, and the laptop\'s own')
                log('     fan state will not be used')
                log('  -> this is the EXPECTED result when not run as administrator')
        elif ec is None and (not EC_ENABLE or uniwill_ec is None):
            log('laptop EC: disabled')
        return (th is not None) or (ec is not None)

    cooler = None
    absent_logged = False

    def connect(quiet=False):
        """(Re)open the cooler.  Returns True on success.

        quiet=True while we already know it is away -- otherwise the log fills
        with one 'open failed' line every retry for the whole trip.
        """
        nonlocal cooler
        try:
            if cooler:
                try: cooler.close()
                except Exception: pass
            cooler = DryCooler() if DRY_RUN else Cooler()
            return True
        except Exception as e:
            if not quiet:
                log('cooler open failed: %s' % e)
            cooler = None
            return False

    # !!! NEVER EXIT JUST BECAUSE THE COOLER IS UNPLUGGED !!!
    # The laptop gets carried around without the cooler, so "no cooler at
    # startup" is a normal situation, not a fatal one.  The first version
    # returned 1 here, which meant: boot without the cooler on the desk and
    # the controller dies for the rest of the session -- and stays dead even
    # after the cooler is plugged back in.  Instead, idle cheaply and keep
    # looking; this program costs ~0.02% of one core while doing nothing.
    if not connect():
        log('cooler not plugged in -- idling until it appears')
        absent_logged = True
    else:
        log('cooler opened')
        if not ensure_sensors():
            log('FATAL: no temperature source at all')
            return 1

    # Start from wherever the fan already is, not from the floor.  Restarting
    # this program (or logging in again) should not produce an audible
    # dip-and-spin-up cycle before it settles back to the same temperature it
    # was already handling.
    rpm = FLOOR_RPM
    if cooler:
        try:
            cur = cooler.last_rpm()
            if cur:
                rpm = max(FLOOR_RPM, min(MAX_RPM, cur))
                log('starting from the fan\'s current speed: %d rpm' % rpm)
        except Exception:
            pass

    hot_ticks = 0
    last_sent = None
    # !!! two counters, NOT one !!!
    # These were a single 'fails'.  A successful WRITE reset it to 0, so a
    # persistently broken READ never reached the reconnect threshold --
    # measured 2026-10-09: the log showed (1)(2)(1)(2)... for half an hour
    # while "reconnecting to the cooler" never fired once.  A write and a
    # read are different USB endpoints and fail independently, so count them
    # separately; a good write must NOT clear a bad read's streak.
    write_fails = 0
    read_fails = 0
    absent_since = time.time()
    t_start = time.time()
    ema = None                       # smoothed temperature; see TEMP_EMA_ALPHA
    last_ec, last_ec_s = None, None  # last full EC sample, and when it was taken

    # ---- link-loss forensics ----------------------------------------------
    # "write failed" on its own says nothing about WHY.  A reader coming back
    # to it days later could not tell whether the fan had been at 1200 rpm or
    # 4300 rpm, how hot the machine was, or whether the link came back a
    # second later or never.  Keep the last healthy cycle verbatim and replay
    # it when the link dies -- that is the state worth knowing.
    last_ctx = None                  # formatted line of the last healthy cycle
    last_ok_ts = 0.0                 # when that cycle finished

    # Starts now, but stays silent until the GPU is actually warm -- see
    # ThrottleWatch.  Daemon thread: it must never keep the process alive.
    watch = ThrottleWatch()
    watch.start()

    def reconnect(reason, n):
        """Say what was lost, reopen the device, report how long it was gone."""
        log('---- LINK LOST: %d %s failures in a row ----' % (n, reason))
        if last_ctx is None:
            log('     no healthy cycle yet -- died before the first one')
        else:
            log('     last healthy cycle %.1f s earlier:' % (time.time() - last_ok_ts))
            log('     ' + last_ctx)
        log('  reconnecting to the cooler')
        ok = connect()
        if ok:
            if last_ok_ts:
                log('  reconnected -- link was down %.1f s'
                    % (time.time() - last_ok_ts))
            else:
                log('  reconnected')
        return ok

    try:
        while True:
            try:
                # ---- is the cooler here yet? -------------------------------
                if cooler is None:
                    if connect(quiet=True):
                        if absent_logged and absent_since:
                            log('cooler connected -- back after %.0f s away'
                                % (time.time() - absent_since))
                        else:
                            log('cooler connected -- taking over the fan')
                        if not ensure_sensors():
                            log('FATAL: no temperature source at all')
                            return 1
                        absent_logged = False
                        rpm = FLOOR_RPM
                        try:
                            cur = cooler.last_rpm()
                            if cur:
                                rpm = max(FLOOR_RPM, min(MAX_RPM, cur))
                        except Exception:
                            pass
                        last_sent = None
                        write_fails = 0
                        read_fails = 0
                    else:
                        if not absent_logged:
                            log('cooler not plugged in -- idling until it appears')
                            absent_logged = True
                            absent_since = time.time()
                        elif time.time() - absent_since > 300:
                            log('still no cooler after %d min -- still idling'
                                % int((time.time() - absent_since) / 60))
                            absent_since = time.time()
                        write_status(state='absent')
                        time.sleep(CONNECT_RETRY_S)
                        continue

                # ---- laptop state: its temperature and its own fans -------
                # Rate-limited to EC_INTERVAL_S -- see the note on that
                # constant.  Between samples the previous reading is reused;
                # the temperature only feeds an EMA that has barely moved in
                # that time, and the rest is for the log.
                #
                # !!! the reuse is INSIDE the "ec is not None" branch on
                # purpose !!!  Hoisting it out means that once the EC goes
                # away, last_ec keeps supplying a stale temperature forever
                # and the PDH fallback is never reached -- the machine would
                # be driven by a reading from minutes ago.
                ec_s = None
                if ec is not None:
                    if last_ec_s is None or time.time() - last_ec_s >= EC_INTERVAL_S:
                        try:
                            ec_s = ec.sample()
                            last_ec_s = time.time()
                            last_ec = ec_s
                        except Exception as e:
                            log('laptop EC read failed: %s -- rebinding' % e)
                            try:
                                ec = uniwill_ec.UniwillEc()
                                log('  laptop EC rebound: %s' % ec.instance)
                            except Exception as e2:
                                log('  and the rebind failed too: %s' % e2)
                                ec = None
                    else:
                        ec_s = last_ec

                pdh_temp = None
                if th is not None:
                    try:
                        pdh_temp = th.read()
                    except Exception as e:
                        log('temperature read threw: %s -- rebuilding the query' % e)
                        try:
                            th.close()      # free the old query BEFORE the new one
                        except Exception:
                            pass
                        try: th = ThermalReader()
                        except Exception as e2:
                            log('  and the rebuild failed too: %s' % e2)
                            th = None

                # Prefer the EC reading: it is the same number the laptop
                # builds its own fan curve on, so we end up agreeing with the
                # hardware rather than second-guessing it.
                temp, temp_src = None, '-'
                if ec_s:
                    t = [v for v in (ec_s.get('cpu_c'), ec_s.get('gpu_c')) if v]
                    if t:
                        temp, temp_src = max(t), 'EC '
                if temp is None and pdh_temp is not None:
                    temp, temp_src = pdh_temp, 'PDH'

                # raw_temp = what the sensor said this instant.  It is what
                # the emergency test uses and what gets logged.  `temp` then
                # becomes the smoothed value the curve is driven with.
                raw_temp = temp
                if raw_temp is not None:
                    if ema is None:
                        ema = raw_temp
                    else:
                        ema += TEMP_EMA_ALPHA * (raw_temp - ema)
                    temp = ema

                target = curve(temp)
                if target is None:
                    log('temp unreadable this cycle -- holding at %d' % rpm)
                    time.sleep(INTERVAL_S)
                    continue

                # ---- decide ------------------------------------------------
                # Coordination: if the EC is already driving the laptop's own
                # fans hard, the laptop is already loud, so help properly.
                #
                # !!! the FIRST version capped this at NOISY_RPM and it was
                # inert !!!  curve() already sits ON the noise line from 75 C
                # upward, so `target + assist` then `min(..., NOISY_RPM)` left
                # the target exactly where it started -- the term was computed,
                # logged, and thrown away every single cycle.  Measured
                # 2026-10-07: 17 consecutive cycles at 74..77 C, all target
                # 3150.  It may raise the target past the noise line; the
                # ceiling is the device maximum, not the noise line.
                pwm = ec_s.get('pwm1') if ec_s else None
                assist = laptop_assist(pwm)
                coord = False
                if assist:
                    raised = min(MAX_RPM, target + assist)
                    if raised > target:
                        coord, target = True, raised

                # ---- quiet mode clamp -------------------------------------
                # Applied AFTER the laptop-assist term (we do not want to help
                # loudly while the user asked for a quiet machine) and BEFORE
                # the one-shot boost (a manual 强冷 must still win).
                quiet_now = False
                if read_quiet():
                    if raw_temp is None or raw_temp < QUIET_OVERRIDE_C:
                        quiet_now = True
                        if target > QUIET_CAP:
                            target = QUIET_CAP

                # ---- one-shot boost (the tray's 强冷 button) --------------
                # A FLOOR on the target, applied here so everything below --
                # the spike filter, the deadband, the rate limiter -- already
                # sees it as an ordinary demand.  max(), not assignment: if
                # the machine is hot enough that the curve wants more than the
                # boost speed, the boost must not slow the fan down.
                boost, boost_left = read_boost()
                if boost:
                    target = max(target, BOOST_RPM)

                # Below EMERGENCY_FROM, require sustained heat before a big
                # jump so a passing spike does not spin the fan up.  At or
                # above it the machine is genuinely hot, so drop the filter.
                # !!! raw_temp, not the smoothed one !!!  Smoothing is there to
                # ignore noise, not to sit on a genuine spike.
                emergency = raw_temp is not None and raw_temp >= EMERGENCY_FROM
                # A boost is a deliberate request to get loud NOW, so it skips
                # the "wait for sustained heat" filter exactly as emergency
                # does -- otherwise the first two cycles would crawl upward at
                # MAX_UP and the minute would be half gone before it arrived.
                urgent = emergency or boost
                if target > rpm + MAX_UP and not urgent:
                    hot_ticks += 1
                    if hot_ticks < SPIKE_TICKS:
                        target = rpm + MAX_UP
                else:
                    hot_ticks = 0

                # hysteresis on the way down: do not drop until clearly cooler
                if target < rpm:
                    t2 = curve(temp - HYST_DEG)
                    if t2 is not None and t2 > target:
                        target = t2

                # Do not chase moves too small to hear.  Compared against the
                # COMMANDED rpm, not the device's reported one, so the
                # device's own +/-150 rpm wobble cannot itself trigger a move.
                if not urgent and abs(target - rpm) < TARGET_DEADBAND:
                    target = rpm

                # rate limit (asymmetric), then clamp to the device's range
                cap_up = MAX_UP * 3 if urgent else MAX_UP
                step = max(-MAX_DOWN, min(cap_up, target - rpm))
                rpm = max(FLOOR_RPM, min(MAX_RPM, rpm + step))

                # ---- write -------------------------------------------------
                if rpm != last_sent:
                    try:
                        cooler.set_rpm(rpm)
                        last_sent = rpm
                        write_fails = 0
                    except Exception as e:
                        write_fails += 1
                        log('write failed (%d): %s' % (write_fails, e))
                        last_sent = None
                        write_status(state='lost', rpm=rpm, actual=None,
                                     temp=temp, raw=raw_temp,
                                     src=temp_src.strip(), pwm=pwm,
                                     gpu=(ec_s.get('gpu_c') if ec_s else None))
                        if write_fails >= 3:
                            reconnect('write', write_fails)
                            write_fails = 0
                            read_fails = 0
                        time.sleep(1)
                        continue

                # ---- read back ---------------------------------------------
                try:
                    got = cooler.last_rpm()
                    read_fails = 0        # the link answered; clear the streak
                except Exception as e:
                    # a stale handle after sleep/resume lands here
                    read_fails += 1
                    log('heartbeat read failed (%d): %s' % (read_fails, e))
                    # One bad read is noise; a run of them is the "half dead"
                    # state that precedes a full drop (write still works, the
                    # device has stopped answering).  Surface it from the
                    # second one on, so the indicator warns before it dies.
                    if read_fails >= 2:
                        write_status(state='degraded', rpm=rpm, actual=None,
                                     temp=temp, raw=raw_temp,
                                     src=temp_src.strip(), pwm=pwm,
                                     gpu=(ec_s.get('gpu_c') if ec_s else None))
                    if read_fails >= 3:
                        reconnect('read', read_fails)
                        read_fails = 0
                        write_fails = 0
                    time.sleep(INTERVAL_S)
                    continue

                laptop = ''
                if ec_s:
                    # CPU and GPU side by side.  The curve takes whichever is
                    # hotter, and until 2026-11-16 only the CPU number was
                    # logged -- so there was no way to tell afterwards which
                    # one had actually driven the fan, or whether the GPU
                    # sensor was even reading.  (It is: measured GPU 49 C
                    # against CPU 82 C at idle.)  gpu sits right after the
                    # CPU number, so the older 'laptop NNNC' pattern still
                    # matches what came before it.
                    laptop = ('   | laptop %sC gpu %sC fan %s/%s duty %s' %
                              (ec_s.get('cpu_c'), ec_s.get('gpu_c'),
                               ec_s.get('fan1_rpm'), ec_s.get('fan2_rpm'),
                               pwm))
                tags = ''
                if coord:
                    tags += '   [COORD +%d: laptop fans straining]' % assist
                if emergency:
                    tags += '   [EMERGENCY PAST THE NOISY LINE]'
                if boost:
                    tags += '   [BOOST %ds left]' % int(boost_left)
                # Heat / throttle markers.  These change NOTHING about the
                # fan; they exist so that "was this session merely warm, or
                # was the hardware actually at its limit" is answerable from
                # the log months later.
                gpu_c = ec_s.get('gpu_c') if ec_s else None
                cpu_c = ec_s.get('cpu_c') if ec_s else None
                hot = []
                if cpu_c is not None and cpu_c >= CPU_HOT_C:
                    hot.append('c%d' % cpu_c)
                if gpu_c is not None and gpu_c >= GPU_HOT_C:
                    hot.append('g%d' % gpu_c)
                if hot:
                    tags += '   [HOT %s]' % ' '.join(hot)
                if watch.throttled and watch.throttled != UNKNOWN:
                    tags += '   [GPU THROTTLE:%s]' % watch.throttled
                watch.sample(gpu_c)
                # Kept in a variable so reconnect() can replay the last
                # healthy cycle verbatim -- see link-loss forensics above.
                data_line = ('%s %4.1f C raw %s   curve %4d   target %4d   '
                             'sent %4d   actual %s%s%s' %
                             (temp_src, temp,
                              ('%4.1f' % raw_temp) if raw_temp is not None else '  --',
                              curve(temp), target, rpm,
                              got if got else '?', laptop, tags))
                log(data_line)
                last_ctx = data_line
                last_ok_ts = time.time()
                write_status(state='ok', rpm=rpm, actual=got, temp=temp,
                             raw=raw_temp, src=temp_src.strip(), pwm=pwm,
                             gpu=(ec_s.get('gpu_c') if ec_s else None),
                             boost=(int(boost_left) if boost else 0))

            except Exception as e:
                # Nothing in one cycle should ever be able to kill the loop --
                # if this program dies the fan simply keeps its last setting,
                # which is safe but means the cooling is no longer automatic.
                log('unexpected error in cycle: %r -- continuing' % e)

            time.sleep(INTERVAL_S)

            if RUN_SECONDS and time.time() - t_start >= RUN_SECONDS:
                log('reached --seconds %d -- stopping' % RUN_SECONDS)
                break

    except KeyboardInterrupt:
        log('interrupted')
    finally:
        try: watch.stop()
        except Exception: pass
        if cooler:
            cooler.close()
        if th is not None:
            try: th.close()
            except Exception: pass
        log('=== blkshark-fan stop ===')
    return 0


if __name__ == '__main__':
    import argparse
    ap = argparse.ArgumentParser(description='BRB02 cooler fan controller')
    # VID/PID overrides exist so the "cooler is not here" path can be tested
    # WITHOUT unplugging the hardware -- point them at an id nothing matches
    # and the program must idle gracefully instead of dying.
    ap.add_argument('--vid', type=lambda s: int(s, 0), default=VID)
    ap.add_argument('--pid', type=lambda s: int(s, 0), default=PID)
    # --dry-run exercises the whole decision path (EC read, curve, assist,
    # rate limits) and logs what it WOULD send, without opening the cooler.
    # Use it to watch the new logic without fighting the instance that is
    # already holding the HID device open.
    ap.add_argument('--dry-run', action='store_true')
    # --log exists so a dry run does not interleave its lines with the
    # instance that is already running and writing blkshark-fan.log.
    ap.add_argument('--log', default=LOG)
    # --seconds N lets a test run end itself, instead of needing a blunt
    # `taskkill /IM python.exe` that could take down unrelated python
    # processes.  0 (the default) means run forever, i.e. normal operation.
    ap.add_argument('--seconds', type=int, default=0)
    a = ap.parse_args()
    VID, PID = a.vid, a.pid
    DRY_RUN = a.dry_run
    LOG = a.log
    RUN_SECONDS = a.seconds
    sys.exit(main())
