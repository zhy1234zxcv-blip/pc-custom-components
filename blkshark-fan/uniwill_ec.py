#!/usr/bin/env python3
"""
uniwill-ec.py -- read the laptop's own EC (temperature, fan rpm, fan duty).

WHY THIS EXISTS
    The BRB02 cooler is an ASSISTANT.  Until now it only knew the CPU
    temperature -- it had no idea how hard the laptop's own fans were already
    working.  This module supplies that missing signal, so the controller can
    help harder when the laptop is straining and stay quiet when it is not.

    It also gives a temperature that is better than the one we were using:
    this is the SAME number the laptop's own EC uses to run its fan curve, so
    the two of us are not disagreeing about how hot the machine is.

HOW (reverse-engineered, verified on this machine 2026-10-07)
    Manufacturer Uniwill (MECHREVO is a Uniwill ODM).  Their Windows EC
    interface is the WMI class AcpiTest_MULong on the ACPI\\PNP0C14 device:

        GetSetULong(Data: u64, Return: u32)

    Data, starting at the least significant byte:
        bytes 0-1 : 16-bit EC address
        bytes 2-3 : 16-bit data       (0 when reading)
        bytes 4-5 : 16-bit operation  (0x0100 = read, 0x0000 = write)
        bytes 6-7 : reserved 0

        READ  =>  (0x0100 << 32) | address

    Return's LOW BYTE is the data.  The upper 24 bits are garbage -- measured:
    the same register read three times gave 0x740D / 0x330D / 0xFA0C, where
    only the low byte was stable.  0xFEFEFEFE means the EC did not answer.

    Register addresses come from the Linux kernel driver
    drivers/platform/x86/uniwill/uniwill-acpi.c

IMPORTANT
    This module only ever READS.  The write operation (0x0000) is not
    implemented anywhere here, on purpose.

    Reading the EC requires administrator: ACPI\\PNP0C14 refuses a
    non-elevated Get().  Callers must treat "not available" as normal and
    carry on without it -- never let a missing EC take the cooling down.

ASCII ONLY.
"""

import time

VENDOR_DEVICE = r'ACPI\PNP0C14'

# ---------------------------------------------------------------- registers --
# From drivers/platform/x86/uniwill/uniwill-acpi.c
CPU_TEMP   = 0x043E   # 1 byte, degrees C
GPU_TEMP   = 0x044F   # 1 byte, degrees C
FAN1_RPM_H = 0x0464   # big-endian 16-bit: 0x0464 is the HIGH byte
FAN1_RPM_L = 0x0465   #                   0x0465 is the LOW  byte
FAN2_RPM_H = 0x046C
FAN2_RPM_L = 0x046D
PWM1_DUTY  = 0x075B   # 0..255
PWM2_DUTY  = 0x075C   # 0..255

READ_OP    = 0x0100   # the operation field value that means "read"
EC_FAILED  = 0xFEFEFEFE


class EcUnavailable(Exception):
    """Raised when the EC cannot be reached (usually: not elevated)."""


class UniwillEc:
    """Bound handle to the Uniwill EC over WMI."""

    def __init__(self, instance_hint=None):
        import win32com.client          # pywin32 -- already installed here

        self._svc = None
        self._obj = None
        self.instance = None

        try:
            locator = win32com.client.Dispatch('WbemScripting.SWbemLocator')
            self._svc = locator.ConnectServer('.', 'root\\WMI')
        except Exception as e:
            raise EcUnavailable('cannot open root\\WMI: %s' % e)

        try:
            objs = self._svc.ExecQuery('SELECT * FROM AcpiTest_MULong')
        except Exception as e:
            raise EcUnavailable('AcpiTest_MULong not queryable: %s' % e)

        # !!! the try has to wrap the LOOP, not just the query !!!
        # win32com walks the result set lazily, and on a non-elevated session
        # the access-denied surfaces from its own dynamic-dispatch
        # __getitem__ while iterating -- not from ExecQuery.  Measured
        # 2026-10-07: the first version let a raw traceback escape here
        # instead of the EcUnavailable the caller is written to expect.
        cands = []
        try:
            for o in objs:
                try:
                    name = str(o.InstanceName)
                except Exception:
                    continue
                if not name.startswith(VENDOR_DEVICE):
                    continue
                try:
                    active = bool(o.Active)
                except Exception:
                    active = True
                if active:
                    cands.append((name, o))
        except Exception as e:
            raise EcUnavailable('cannot enumerate AcpiTest_MULong: %s' % e)

        if not cands:
            raise EcUnavailable('no active AcpiTest_MULong instance')

        # A hint wins; otherwise try the documented order, then everything.
        order = []
        if instance_hint:
            order.append(instance_hint)
        order += [n for n, _ in cands if n not in order]

        by_name = dict(cands)
        last_err = None
        for name in order:
            o = by_name.get(name)
            if o is None:
                continue
            try:
                probe = self._call(o, CPU_TEMP)
            except Exception as e:
                last_err = e
                continue
            if probe is None:                 # EC answered with a failure code
                last_err = 'EC returned a failure code'
                continue
            self._obj, self.instance = o, name
            self._name_of = by_name
            return

        raise EcUnavailable('bound no usable instance (%s)' % (last_err,))

    # ------------------------------------------------------------------ raw --
    def _call(self, obj, addr):
        """READ one EC byte.  Returns int 0..255, or None on a failure code."""
        data = (READ_OP << 32) | (addr & 0xFFFF)
        inparams = obj.Methods_('GetSetULong').InParameters.SpawnInstance_()
        inparams.Properties_.Item('Data').Value = data
        out = obj.ExecMethod_('GetSetULong', inparams)
        ret = int(out.Properties_.Item('Return').Value) & 0xFFFFFFFF
        if ret == EC_FAILED:
            return None
        return ret & 0xFF                     # only the low byte is real

    def read(self, addr):
        """READ one EC byte through the bound instance."""
        if self._obj is None:
            raise EcUnavailable('no bound instance')
        try:
            return self._call(self._obj, addr)
        except Exception:
            # the object can go stale across sleep/resume -- rebind once
            self._rebind()
            return self._call(self._obj, addr)

    def _rebind(self):
        for name, o in self._name_of.items():
            try:
                if self._call(o, CPU_TEMP) is not None:
                    self._obj, self.instance = o, name
                    return
            except Exception:
                continue
        raise EcUnavailable('all instances stopped answering')

    # -------------------------------------------------------------- sample --
    def sample(self):
        """One full reading.  Any field that fails comes back as None.

        Cost: 8 EC reads.  The OEM software deliberately waits ~6 ms after
        each EC access to avoid flooding it over LPC, and the kernel driver
        mirrors that, so budget roughly 50 ms per sample.
        """
        def b(addr):
            try:
                return self.read(addr)
            except Exception:
                return None

        def be16(hi_addr, lo_addr):
            h, l = b(hi_addr), b(lo_addr)
            if h is None or l is None:
                return None
            rpm = (h << 8) | l
            # sanity: a laptop fan is 0..~8000 rpm.  Anything else means the
            # byte order is wrong or the EC answered nonsense -- do not pass
            # a wild number on to the control law.
            return rpm if 0 <= rpm <= 8000 else None

        s = {
            'cpu_c':     b(CPU_TEMP),
            'gpu_c':     b(GPU_TEMP),
            'fan1_rpm':  be16(FAN1_RPM_H, FAN1_RPM_L),
            'fan2_rpm':  be16(FAN2_RPM_H, FAN2_RPM_L),
            'pwm1':      b(PWM1_DUTY),
            'pwm2':      b(PWM2_DUTY),
        }
        # temperatures: only 0..130 C is believable
        for k in ('cpu_c', 'gpu_c'):
            if s[k] is not None and not (0 < s[k] < 130):
                s[k] = None
        s['ts'] = time.time()
        return s

    def fan_rpm(self):
        """Whichever of the two fans is turning faster, or None."""
        v = [x for x in (self.sample().get('fan1_rpm'),
                         self.sample().get('fan2_rpm')) if x]
        return max(v) if v else None


# ------------------------------------------------------------------ self-test
if __name__ == '__main__':
    import sys

    print('uniwill-ec self-test')
    try:
        ec = UniwillEc()
    except EcUnavailable as e:
        print('  UNAVAILABLE: %s' % e)
        print('  (this is the expected result when not run as administrator)')
        sys.exit(2)

    print('  bound instance: %s' % ec.instance)
    print()
    print('  %-8s %-8s %-9s %-9s %-6s %-6s' %
          ('cpu', 'gpu', 'fan1', 'fan2', 'pwm1', 'pwm2'))
    for _ in range(5):
        s = ec.sample()
        fmt = lambda v: '-' if v is None else str(v)
        print('  %-8s %-8s %-9s %-9s %-6s %-6s' % (
            fmt(s['cpu_c']), fmt(s['gpu_c']),
            fmt(s['fan1_rpm']), fmt(s['fan2_rpm']),
            fmt(s['pwm1']), fmt(s['pwm2'])))
        time.sleep(1)
    sys.exit(0)
