# Audio brief template — "Inside the Hall" immersive mix

Paste-ready script for asking for an immersive ensemble-audio mix from multi-recorder
field sources. Derived from the measured May-16 choral workflow (see `STACK-LOG.md`
2026-12-02 notes): audit-first, timecode sync, Mid/Side source blending, measured
verification. Fill the angle-bracket blanks; everything else is a standing rule.

---

```
AUDIO TASK — "Inside the Hall" immersive mix for <project name>
Sources: <folder path> — Tascam <model/takes> + Zoom <model/takes>, all 32-bit float
96 kHz, UltraSync jam-synced. Camera scratch: <MOV files> (24-bit, sync only).

Do it in this order:

1. AUDIT FIRST (numbers before any plugin): per take — program levels, noise floor,
   50/60 Hz hum harmonics, over-0 dBFS peaks (verify float over-range vs true flat-top
   clipping before calling it clipped), and stereo image (S/M ratio + inter-channel
   coherence, per band). Report the table before proposing the mix.

2. SYNC: Resolve "Sync Clips by Timecode" against UltraSync TC; mute camera audio
   after sync.

3. BUILD (adjust to audit results, not defaults):
   - Center/Mid: cleanest-floor take (Tascam). De-hum/notch if hum measured. Trim so
     float over-range peaks land at or below 0 dBFS in the mix.
   - Width: wide-image take (Zoom) -> Fairlight Imager, Mid muted, Side only, blended
     6-12 dB under center. Verify Side-band SNR >= ~35 dB before choosing blend depth.
   - Hall: Fairlight Reverb send, short pre-delay 15-25 ms, tail matched to the venue.
   - Bus: Fairlight Imager at most +10-15%. No close-vocal plugins (CLA/Silk/de-esser/
     pitch-tune) on far-field ensemble stems. No DeReverb processing — it erases the
     space being built.

4. VERIFY THE RESULT (same instruments as step 1): post-mix S/M and coherence, hum
   residual gone, loudness target <-16 LUFS web / -23 LUFS broadcast>, render 24-bit
   or float with mix bus peaking at or below 0 dBFS.

Deliver: graded report with before/after measurements + timeline/versions named <prefix>_*.
```

---

## Why each gate exists (measured provenance)

- **Audit before plugins:** on the May-16 sources the audit found the "clean" recorder
  was effectively dual-mono (S/M −65 dB, coherence 1.00) while the hissy recorder held
  the only real stereo image (S/M −4 dB, coherence 0.13–0.45) — the opposite of what
  level statistics alone suggested. Any plugin choice made before that measurement
  would have been wrong.
- **Float over-range vs clipping:** 32-bit-float peaks above 0 dBFS are legal,
  recoverable data. Only identical-value flat-top runs are true clipping. Distinguishing
  them changes the remedy from "repair/replace" to "trim −4 to −6 dB".
- **Side-band SNR >= ~35 dB:** uncorrelated recorder hiss concentrates in the Side
  channel; measuring Side noise floor (−72.5 dBFS measured) vs program Side level
  sets the safe blend depth before the hiss becomes audible.
- **No close-vocal/spatial plugins on far-field stems:** single-voice tools (de-esser,
  breath removal, pitch correction, de-reverb) target problems that far-field ensemble
  mics measurably do not carry, and de-reverb removes the room that the mix goal is to
  preserve. Width comes from source blending (Mid from the low-noise take, Side from
  the wide take), not from width plugins on a mono source.
- **Render ceiling:** a float mix with >0 dBFS content burned to 24-bit integer at
  unity is where real clipping would finally occur; keep the bus <= 0 dBFS at render.
