#!/usr/bin/env python3
"""
blkshark-sweep.py -- find the cooler speeds that buzz.

WHY THIS EXISTS
    The owner reported 2026-10-07 that the cooler around 25% (about 1125 rpm)
    produces a low-frequency resonance that is worse to listen to than 70%.
    25% is right where the controller's floor sits, so the fix is not a
    smarter curve -- it is to never COMMAND a speed in that band.  But the
    band has to be measured, and only ears can measure it.  This walks the
    fan up in steps and asks.

HOW TO USE IT
    Run it through the sweep .bat, which takes the controller off the fan
    first (otherwise the controller overwrites every speed this sets) and
    puts it back afterwards.  Then, for each step: listen, and answer.

        y  = this speed buzzes / is unpleasant
        n  = this speed is fine
        s  = skip (move on without judging)
        q  = quit now

    The speed stays applied the whole time you are deciding, so you can go
    back and forth between steps by answering and letting it move on... it
    does NOT go back, so judge carefully at each step.

ANSWER HONESTLY AND COMPARATIVELY
    The useful result is not "which ones are bad" but "where does it start
    and where does it end".  Do not judge each one in isolation -- compare
    it with the step before.

SAFETY
    Only SetCoolingConfig is ever sent, same as the controller.  The fan is
    always left at a safe speed on the way out, including on Ctrl-C or an
    error, because leaving it mid-sweep would be worse than the problem
    being measured.

ASCII ONLY -- this prints to a GBK console.
"""

import os
import sys
import time

try:
    import hid
except ImportError:
    sys.stderr.write("hidapi missing -- run:  python -m pip install hidapi\n")
    sys.exit(2)

# !!! the answers are written here AS THEY ARE GIVEN !!!
# The first version only printed them, and a console's scrollback dies with
# the process -- so a completed sweep left nothing behind and the numbers had
# to be asked for again.  One line per step, so a run that is interrupted
# still keeps everything up to that point.
LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                   'blkshark-sweep.log')


def note(line):
    try:
        with open(LOG, 'a', encoding='ascii', errors='replace') as f:
            f.write(time.strftime('%Y-%m-%d %H:%M:%S  ') + line + '\n')
    except Exception:
        pass

VID, PID = 0xE2B7, 0x7001
MODE_ID  = 0x04
SETTLE_S = 4.0          # let the fan reach the new speed before judging
LEAVE_AT = 3000         # where to park when finished (a speed that is known
                        # to be well clear of the low-frequency band)

# !!! the sweep MUST be given a clean starting point !!!
# Measured 2026-10-07 on a dry run: the controller is stopped with the fan
# still up around 3000, so the first few steps were judged while the fan was
# still spinning DOWN -- step 3 asked for 1400 and the device reported 870.
# That is exactly the low band this sweep exists to measure, so a bad start
# would corrupt the answer where it matters most.  Park at the first point
# and wait this long before step 1 begins.
PRE_ROLL_S = 12.0

# ...and re-read the settled speed right before the prompt, so what is
# printed is what the ears are judging rather than a value from mid-transient.
SETTLE_CHECK_S = 1.5

# Dense at the bottom, where the complaint is, sparse on top for reference.
POINTS = [1200, 1300, 1400, 1500, 1600, 1700, 1800, 2000, 2200, 2400,
          2700, 3000, 3150, 3500, 4000, 4350]


def pad(f):
    return bytes([0x00]) + f + bytes(64 - len(f))


def rpm_frame(rpm):
    return bytes([0xA5, 0x09, 0x24, 0x00, 0x00, MODE_ID,
                  rpm & 0xFF, (rpm >> 8) & 0xFF, 0xB1])


def rpm_of(raw):
    if len(raw) >= 6 and raw[0] == 0xA5 and raw[1] == 0x07 and raw[2] == 0x06:
        return raw[3] | (raw[4] << 8)
    return None


def settle(dev, seconds):
    """Hold for `seconds`, returning the LAST heartbeat rpm seen."""
    t0, last = time.time(), None
    while time.time() - t0 < seconds:
        d = dev.read(64, 200)
        if d:
            r = rpm_of(bytes(d))
            if r is not None:
                last = r
    return last


def main():
    cands = hid.enumerate(VID, PID)
    if not cands:
        print("cooler not found -- is it plugged in?")
        return 1
    dev = hid.device()
    dev.open_path(cands[0]['path'])

    bad, good, skipped = [], [], []

    print("=" * 64)
    print("  COOLER RESONANCE SWEEP")
    print("=" * 64)
    print("  %d steps.  For each one: listen, then answer" % len(POINTS))
    print("      y = buzzes / unpleasant      n = fine")
    print("      s = skip                     q = quit now")
    print()
    print("  Judge by COMPARISON with the previous step, not in isolation.")
    print()

    try:
        # park at the first point and let it actually get there -- see
        # PRE_ROLL_S.  Without this the opening steps are judged mid-transient.
        print("  settling at %d rpm before we start..." % POINTS[0])
        dev.write(pad(rpm_frame(POINTS[0])))
        settle(dev, PRE_ROLL_S)
        print("  ok.")
        print()

        for i, target in enumerate(POINTS, 1):
            dev.write(pad(rpm_frame(target)))
            settle(dev, SETTLE_S)
            # re-read now that it has had time, so the printed speed is the
            # speed being judged
            actual = settle(dev, SETTLE_CHECK_S)
            print("-" * 64)
            print("  [%2d/%d]   asked %d rpm   ->   device reports %s" %
                  (i, len(POINTS), target, actual if actual else "?"))
            while True:
                try:
                    ans = input("           buzzes?  [y/n/s/q] : ").strip().lower()
                except EOFError:
                    ans = 'q'
                if ans in ('y', 'n', 's', 'q'):
                    break
                print("           please answer y, n, s or q")
            if ans == 'y':
                bad.append(target)
            elif ans == 'n':
                good.append(target)
            elif ans == 's':
                skipped.append(target)
            else:
                print("  quitting early")
                note('quit at step %d (%d rpm)' % (i, target))
                break
            note('step %2d  asked %4d  device %s  answer %s'
                 % (i, target, actual if actual else '?', ans))
    except KeyboardInterrupt:
        print("\n  interrupted")
    finally:
        dev.write(pad(rpm_frame(LEAVE_AT)))
        time.sleep(0.6)
        dev.close()

    print()
    print("=" * 64)
    print("  RESULT")
    print("=" * 64)
    note('RESULT  bad=%s  fine=%s  skipped=%s' % (bad, good, skipped))
    print("  buzzes  : %s" % (bad if bad else "(none)"))
    print("  fine    : %s" % (good if good else "(none)"))
    if skipped:
        print("  skipped : %s" % skipped)
    print()
    if bad:
        # A contiguous bad run is the useful shape: the controller can simply
        # be told never to command inside [lo, hi].
        lo, hi = min(bad), max(bad)
        print("  bad band spans %d .. %d rpm" % (lo, hi))
        print()
        print("  Give those two numbers to whoever tunes blkshark-fan.py, and")
        print("  the floor moves above %d while everything else avoids the band." % hi)
    else:
        print("  No buzzing steps reported.")
    print()
    print("  Fan left at %d rpm; the sweep .bat restarts the controller." % LEAVE_AT)
    return 0


if __name__ == '__main__':
    sys.exit(main())
