# Technical Report: MacBook8,1 (CS4208) Audio Enablement — Investigation Notes, Verification Method & Lessons Learned

**Date:** December 2, 2026
**Target Platform:** MacBook8,1 (MacBook Retina, 12-inch, Early 2015), codec SSID `106b:6400`
**Kernel Subsystem:** `sound/hda/codecs/cirrus/cs420x.c`, `Documentation/sound/hd-audio/models.rst`
**Codec:** Cirrus Logic CS4208 (`1013:4208`), HDA controller Intel Wildcat Point-LP (`8086:9ca0`)
**Test kernel:** Ubuntu 26.04.1, `7.0.0-44-generic` (out-of-tree DKMS module; no mainline kernel was installed on the machine)
**Upstream status:** 2-patch v1 series prepared for `linux-sound` (not yet reviewed at the time of writing)

This document records how internal speakers, headphones, the internal microphone and the 4-pole
headset microphone were brought up on MacBook8,1, how the result was verified, and which
debugging mistakes cost the most time. It is meant to be useful to someone attempting the same on
MacBook9,1 / MacBook10,1 or on another odd HDA codec.

> **Scope note.** Only MacBook8,1 was tested. Statements about MacBook9,1 / 10,1 are hypotheses
> and are marked as such.

---

## 1. Executive Summary

| Function | Root cause on stock Linux | Fix |
|---|---|---|
| Internal speakers | Speakers are 4× MAX98357B **TDM digital amplifiers** behind CS4208 digital pin `0x1d` / converter `0x0a`, not an analog output. Generic HDA limits digital PCM to 2 ch, never sets the converter channel count, and never programs the TDM slot coefficients. | `CS4208_MB81` fixup: pin `0x1d` retask, 4ch/44.1 kHz/S16 PCM, `{FL,FR,NA,NA}` chmap, NID `0x24` coefficients, `CVT_CHAN_COUNT = 3`, GPIO0 as amp enable |
| Headphone automute | Speaker "mute" is GPIO0, not a pin control | GPIO0 driven from jack state under a mutex, re-applied on resume |
| Internal mic | Works once the speaker/codec init is right | — |
| 4-pole headset mic | No mechanical jack-sense on pin `0x18`; CS4208 amp indices alias one gain register; external HS3/HS4 DFETs need GPIO4/5; CTIA/OMTP polarity must be detected | `single_adc_amp`, GPIO4/5 high, impedance-detector based type detection (CIR `0x19/0x1a/0x1b`) |
| Suspend/resume | Not audio-related in the end (see §7) | Platform workarounds |

The code part was a few hundred lines. **Most of the effort went into (a) reverse engineering, (b)
making the asynchronous headset detection race-free, and (c) not being fooled by deployment and
suspend-test mistakes.**

---

## 2. Hardware Facts That Drive The Design

- Codec: CS4208, vendor ID `0x10134208`, subsystem `0x106b6400`; the codec sits on a daughter
  board connected by flex cable, PCH `GPIO51` (`AUD_PWR_EN`) is toggled in the DSDT `HDEF._PS0/_PS3`.
- Speakers: 4× Maxim MAX98357B (Class-D, I2S/TDM input, integrated DAC). The two left amplifiers
  latch TDM **slot 4**, the two right ones **slot 12**; slots 0 and 16 are unused. Hence the
  channel map `{ FL, FR, NA, NA }` so userspace does not treat the PCM as 4.0 surround.
- Amplifier enable: codec **GPIO0**. Headphone insertion drives GPIO0 low.
- Combo-jack DFETs (HS3/HS4): codec **GPIO4 and GPIO5**, high while the AFG is in D0.
- Vendor processing widget `0x24` has 128 coefficients ("CIR"); firmware values differ from
  Linux defaults at indices `0x00, 0x03, 0x04, 0x05, 0x1f, 0x33, 0x34, 0x36`.
- Pin `0x18` (headset mic) reports presence only through the CS4208 HS3/HS4 impedance detector.
- Speaker protection: Apple appears to use pin `0x22` as an amplifier feedback (IV-sense) input.
  **Not implemented in Linux** — keep volume moderate.

### Credits
The reverse-engineering foundation comes from Kernel Bugzilla #110561 and its contributors
(Leif Liddy, David Ulricht, Thomas Shirley, Zach Robinson and others). The decisive discovery that
the converter channel count (`verb 0x72d = 3`) must be set came from the Bugzilla thread
(comment #112). Please read their work first:
<https://bugzilla.kernel.org/show_bug.cgi?id=110561>

---

## 3. Speaker Bring-Up: What Was Needed Together

All of these are required at once; missing any one gives silence, which makes it a bad
single-variable debugging problem:

1. Pin `0x1d` retasked as a digital output (`0x904600f0`).
2. A true **4-channel, 44.1 kHz, S16_LE** stream (converter format `0x4013`, 64 bits/frame).
3. Converter `0x0a` channel count = 4 (`AC_VERB_SET_CVT_CHAN_COUNT` = `0x3`). Linux only did this
   for HDMI codecs. **This was the last missing piece for the community.**
4. NID `0x24` coefficients (TDM slot assignment) — `0x04 = 0x0c04` (ch0 slot 4, ch1 slot 12),
   `0x05 = 0x1000` (ch2 slot 0, ch3 slot 16), plus `0x00, 0x03, 0x1f, 0x33, 0x34, 0x36`.
5. Digital converter bits enabled (`DIGI_CONVERT_1 = 0x0111`) so `IEC958 Playback Switch` starts ON.
6. GPIO0 high (amplifier enable) — and it **resets low whenever the codec resumes from power
   save**, so the driver must re-apply it on every `cs_init()`.

### Design decisions in the kernel patch
- All MacBook8,1 state is isolated behind one pointer, `struct cs4208_mb81_data *mb81`, allocated
  only by this fixup. `pahole` confirmed `struct cs_spec` only grew by the 8-byte pointer and the
  private struct is exactly 192 B (3 cache lines, no holes).
- Analog headphone playback must not be mirrored onto the 4-channel TDM converter, so the
  analog→SPDIF share is disabled and `IEC958 Default PCM Playback Switch` is locked read-only.
  (Upstream may prefer a `no_share_spdif` flag in `hda_gen_spec`; asked in the cover letter.)
- Userspace needs a matching `alsa-ucm-conf` profile using `SplitPCM` so PipeWire sees a stereo
  sink over the 4-channel TDM device. A single `Mic` device is deliberate: the kernel's auto-mic
  switches `0x19`/`0x18`; two same-PCM capture devices made PipeWire 1.6 split `HiFi` into
  duplicate profiles.

---

## 4. Headset Microphone: Why It Was The Hard Part

Four independent hardware reasons had to be solved together:

1. **Shared ADC input gain register.** CS4208 ADC input amp indices alias one gain/mute register,
   so generic auto-mic muting the unused index 2 after unmuting index 1 (`0x18`) silently muted
   ADC2. Fix: `codec->single_adc_amp = 1`.
2. **External DFETs.** HS3/HS4 need GPIO4 and GPIO5 high while the AFG is active, and NID `0x24`
   CIR `0x1d` needs DC-detect level `0x0bf6`.
3. **No mechanical jack sense on pin `0x18`.** CTIA vs OMTP vs 3-pole polarity is detected by the
   HS impedance detector (CIR `0x19/0x1a/0x1b`, with a manual comparator fallback) and routed via
   CIR `0x1a`: `0x00a6` CTIA, `0x0059` OMTP, `0x00f3` 3-pole headphone.
4. **Hot-plug during capture.** `dyn_adc_switch` does not propagate `stream_enabled` to the newly
   selected input pin, leaving pin `0x18` in D3; workaround `snd_hda_gen_fix_pin_power()`.

Timing measured on real hardware: after the 500 ms insertion debounce (matches the Cirrus INF
`URSettlingTime = 500`), hardware auto-detection took about 120 ms; `Mic Jack` flipped to `on` at
roughly 500–620 ms after wake.

### An important measured hardware behaviour
With the HDA codec and PCI function both in runtime D3 (`runtime_active_time` constant at
`2350558 ms`), physically plugging in a TRRS headset produced **no wakeup** and no jack event
(`Headphone Jack = off`, `Mic Jack = off` unchanged). So the CS4208 on this machine does **not**
wake the HDA link from D3 on jack plug/unplug. A driver that caches the last detected headset type
across runtime suspend will therefore report stale state if the accessory was swapped in D3.
`cs_init()` consequently re-runs debounced detection on every resume.

---

## 5. Verification Method: SPIN Model Checking Of The Locking

The headset detection is asynchronous work that interacts with jack unsol events, runtime PM
resume/suspend, system suspend, shutdown, and `snd_hda_jack_report_sync()`. Code review (human or
tool) kept finding new "medium" issues each round, so the locking protocol was modelled in
**SPIN 6.5.2** (`cs4208_mb81_verification.pml`, included next to this report) and checked
exhaustively, with **fault-injection negative tests** to prove each property can actually fail.

### What the model contains
Processes: unsol jack events, `hs_detect_work`, runtime PM suspend/resume (including D3 accessory
swaps), system suspend/shutdown, `hda_jackpoll_work`, probe-failure path, and `cs_remove()`.
Safety properties (assertions): no HDA verb after D3/shutdown or after `mb81` is freed; no sleep
while holding `hs_mutex`; detection only after a debounced trigger; quiescent state consistent with
the physical accessory (`reported_mic == (hw_acc == TRRS)`); no two writers in the pin `0x18`
bitfield word at once.

### Result (final model v4)
`37,933,000 states / 88,051,362 transitions / depth 356 / ~82 s / ~1.7 GB → errors: 0`,
full state space, no truncation. Bounds used to keep it tractable: `runs < 2, events < 2,
cycles < 1, d3_swaps < 1`, sequence counter normalised modulo 4. **These bounds are a limitation:**
the proof covers the modelled scenarios, not arbitrary interleavings of arbitrarily many events.

### Bugs the model found that review did not
| Model version | Finding | Found at |
|---|---|---|
| v1 | AB-BA deadlock: `cs_suspend()` calling `cancel_delayed_work_sync()` vs work doing `snd_hda_power_up()` on an aborted suspend | ~2.93M states |
| v3 | Jack callback had no runtime-PM reference → unplug raced D3 resume, and `hs_mutex → runtime PM` inverted the lock order | state 9,241,210, depth 150 |
| v4 | Concurrent read-modify-write of pin `0x18`'s `jack_dirty`/`block_report` bitfield word: `snd_hda_jack_set_dirty_all()` during resume vs an unsol event | 0.75 s, depth 80 |

The v4 finding also led to a measurement: generic `auto_mic` had enabled hardware unsolicited
events on pin `0x18` (`Unsolicited: tag=02, enabled=1`) although that pin has no jack-sense switch.
The fix serialises unsol handling with a runtime-PM reference and disables unsol on pin `0x18`
through the cached write path, so `snd_hda_regmap_sync()` keeps it off after resume.

### Negative tests (all 8 must report `errors: 1`)
| Injected fault | Trips |
|---|---|
| no shutdown drain | verb after shutdown / use-after-free |
| unblocked `report_sync` | stale mic reported after unplug |
| sleep under `hs_mutex` | no-sleep-under-lock |
| stale runtime cache | stale accessory after D3 swap |
| no init debounce | debounce assertion |
| no runtime-PM ref in jack callback | pin `0x18` bitfield writer exclusivity |
| core does not disable unsol on remove | use-after-free |
| spurious pin `0x18` unsol | pin `0x18` bitfield writer exclusivity |

### Honest limits of the approach
- It checks a **model**, not the C code; the model-to-code gap is closed only by reading the code
  paths (e.g. `hda_codec_driver_remove()` calling `snd_hdac_device_disable_unsol()` before
  `->remove()`) and by testing on hardware.
- It cannot find hardware-compatibility issues or policy questions (e.g. whether a probe delay is
  acceptable). Real-hardware measurements are still needed.
- Sound/runtime PM internals were checked against the kernel source for each assumption; one
  subtlety is that `snd_hda_power_up_pm()` skips the runtime-PM get when `codec->core.in_pm > 0`,
  so for serialising against resume the plain `snd_hda_power_up()` is the right call.

---

## 6. Using AI Review Tooling: What Was And Was Not Useful

An LLM-based patch review service was run on every revision (9 rounds):

| Round | Critical | High | Medium | Low |
|---|---:|---:|---:|---:|
| 1 | 0 | 0 | 7 | — |
| 2 | 0 | 1 | 4 | 14 |
| 3 | 0 | 0 | 2 | 15 |
| 4 | 0 | 0 | 1 | 8 |
| 5 | 0 | 0 | 0 | 15 |
| 6 | 0 | 0 | 1 | 10 |
| 7 | 0 | 0 | 3 | 14 |
| 8 | 0 | 0 | 3 | 4 |
| 9 | 0 | 0 | 3 | 5 |

Observations:
- The count did **not** converge to zero; it oscillated. Two findings were mutually contradictory
  across rounds (re-detect on every resume vs. keep the cache) — the real arbiter was the
  hardware measurement in §4, not another review round.
- Some findings were real and worth fixing (e.g. `system_state > SYSTEM_RUNNING` also matches
  `SYSTEM_SUSPEND`; the unplug/`report_sync` race).
- Some were false positives that were disproved by reading the core code (e.g. "`cs_remove()`
  frees data while unsol can still run" — the core already disables and flushes unsol and
  jackpoll before `->remove()`, and during probe the codec is not yet `registered`).
- The most serious bugs (§5 table) were found by the model, not by review.

Takeaway: treat review output as hypotheses; **verify each one against source, a model, or
hardware** before changing code.

---

## 7. Suspend/Resume: A Detour That Looked Like An Audio Bug

After the final change, the machine "woke up immediately after suspend". It was first believed to
be headset-related, then a regression of the driver. It was neither.

### Bisection with `rtcwake -m mem -s 8`
(Sleep time read from `Timekeeping suspended for N seconds`; a healthy sleep is about 8 s.)

| Condition | Sleep time |
|---|---:|
| Default wakeup sources, headset plugged | 2.4–2.8 s (woken early) |
| Default wakeup sources, headset **unplugged** | 1.8 s (woken early) |
| Only `LID0` left enabled in `/proc/acpi/wakeup` | 2.4 s (woken early) |
| CS4208 GPIO4/5, pin `0x18` VREF and unsol, CIR `0x1a` all turned off before suspend | 2.8 s (woken early) |
| **`LID0` disabled** (all other ACPI wake sources disabled) | **7.3 s (full sleep)** |
| **Only `LID0` disabled**, all others default | **7.9 s (full sleep)** |

Conclusion: on this machine, suspending with the lid open wakes it after about 2 s through the
ACPI lid device, independent of the codec and of any headset. `gpe70` incremented once per
suspend; I did not confirm from the DSDT which method it maps to (a scan for `_L70` found none),
so I only claim the `LID0` correlation.

### Practical state for a working S3 on this machine
To get reliable suspend/resume on MacBook8,1 the following were needed, none of which belong to the
audio series:
- `LID0` wakeup disabled (`echo LID0 > /proc/acpi/wakeup`);
- WiFi/Bluetooth kernel modules unloaded before suspending (see
  [brcmfmac D3cold report](brcmfmac-suspend-d3cold-analysis-report.md));
- the separate `spi-pxa2xx` patchset applied (see the SPI reports in this repository).

After that, speakers, headphones and the headset mic worked correctly after S3 resume.

### The deployment mistake that cost debugging time
For a while the DKMS module on the test machine was *not* the code under test. The DKMS
`Makefile` compiles `hda/codecs/cirrus/cs420x.c`, but an updated file had been copied next to the
Makefile (`/usr/src/cs420x-0.1/cs420x.c`), so the old build kept being rebuilt and installed.
Symptoms that should have been caught earlier: `modinfo` `srcversion` did not change after
"redeploying", and a field that the new code clears
(`Node 0x18 Unsolicited: ... enabled=1`) stayed set.
**Rule: after every deploy, compare `srcversion` and one observable behaviour change.**

---

## 8. Tooling Cheat-Sheet

### Reading and writing verbs without `hda-verb`
`hda-verb` was not installed on the test machine. The HDA hwdep device can be used directly
(`HDA_IOCTL_VERB_WRITE` = `_IOWR('H', 0x11, struct { u32 verb; u32 res; })` = `0xc0084811`;
`verb = nid<<24 | verb12<<8 | param8`):

```python
import fcntl, struct
fd = open("/dev/snd/hwC0D0", "r+b", buffering=0)
def verb(nid, v, p=0):
    buf = bytearray(struct.pack("<II", (nid << 24) | (v << 8) | p, 0))
    fcntl.ioctl(fd, 0xc0084811, buf)
    return struct.unpack("<II", buf)[1]

verb(0x18, 0xf08)                       # GET_UNSOLICITED_RESPONSE, pin 0x18
verb(0x01, 0xf15)                       # GET_GPIO_DATA
verb(0x24, 0x500, 0x1a)                 # SET_COEF_INDEX 0x1a (NID 0x24)
hex(verb(0x24, 0xc00))                  # GET_PROC_COEF -> CIR 0x1a
```
Root is required, and writing arbitrary verbs can crash the codec — never unload
`snd_hda_intel` or unbind the PCI function on a machine you cannot afford to reboot.

### Useful observation points
- `/proc/asound/card*/codec#0` — pin defaults, `Unsolicited:` state, GPIO state, power states.
- `/sys/bus/hdaudio/devices/hdaudioC0D0/power/{runtime_status,runtime_active_time}` — proves whether
  the codec woke.
- `/proc/asound/card*/pcm*p/sub0/{status,hw_params}` — who holds a PCM, and in what format.
- `/proc/acpi/wakeup`, `/sys/firmware/acpi/interrupts/gpe*`, `/sys/power/pm_debug_messages`,
  `rtcwake -m mem -s N` and `Timekeeping suspended for N seconds` in `dmesg` — suspend bisection.
- `pahole -C <struct> <obj>`, `checkpatch.pl --strict`, `make W=1`, `sparse` (`C=2`) per commit.
- `modinfo -F srcversion` — to confirm which build is actually installed.

### DKMS on a distribution kernel
Distribution kernels' private HDA structs can differ from `origin/master`. One concrete case:
`struct hda_multi_out` (embedded in `struct hda_gen_spec`) grew 8 bytes after v7.0, so compiling
the current `cs420x.c` against current headers corrupted `struct cs_spec` on the 7.0 kernel. The
DKMS package therefore pins the v7.0 private headers, restricts `BUILD_EXCLUSIVE_KERNEL`, and has a
`PRE_BUILD` check comparing struct sizes against the running kernel's BTF.

---

## 9. Lessons Learned (Short Version)

1. **Reverse engineering needs a reference stack.** Capturing the firmware's codec state (or
   reading Apple's driver layouts) and diffing against Linux's state during playback is what found
   the missing channel-count verb. Many single-variable experiments were "all silent".
2. **Measure hardware behaviour before choosing a policy.** The D3 plug test settled a design
   argument that no number of review rounds could.
3. **Model concurrent code you cannot test exhaustively.** SPIN found three real bugs, one of
   which (the missing runtime-PM reference) the review tool did not report. Always add
   fault-injection to prove the assertions can fail.
4. **Verify claimed fixes took effect** (`srcversion`, observable change) — and don't blame the
   thing you just changed for a platform quirk; bisect the wake sources first.
5. **Keep each commit independently buildable** and rebase before sending.
6. **Be explicit about what was *not* tested** (other MacBook models, speaker protection, bounds
   of the model, wake-source mapping).

---

## 10. Open Items / Not Done

- Speaker protection via pin `0x22` IV-sense.
- Converter `0x0b` / pin `0x1e` and balance between TDM slots (the second amplifier path).
- MacBook9,1 (`106b:6500`) / MacBook10,1 — same hardware family but untested; do not add quirks
  without a tester.
- The `alsa-ucm-conf` profile (SplitPCM) is not yet submitted.
- Whether upstream wants generic-code changes (`no_share_spdif`, `dyn_adc_switch`
  `stream_enabled` propagation) instead of the in-driver workarounds.

## 11. Related Material
- Kernel Bugzilla #110561 (community reverse engineering).
- [Zach's speaker write-up](https://bugzilla.kernel.org/show_bug.cgi?id=110561) (in the Bugzilla thread).
- [brcmfmac D3cold suspend/resume report](brcmfmac-suspend-d3cold-analysis-report.md)
- [NVMe D3cold suspend/resume report](nvme-suspend-d3cold-analysis-report.md)
- [SPI keyboard/trackpad evidence report](spi-keyboard-touchpad-technical-evidence-report.md)
- [SPIN model of the headset locking protocol](cs4208_mb81_verification.pml)
