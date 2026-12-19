#!/usr/bin/env python3
"""render_qc.py — perceptual + compliance QC for rendered video files.

Complements the davinci-resolve-mcp render tool's STRUCTURAL verification
(ffprobe-level: container/codec/duration) with content-level checks:

  1. STRUCTURE  — streams, codecs, resolution/fps, duration, size (ffprobe)
  2. INTEGRITY  — full decode scan (ffmpeg -v error): corrupt/unrenderable output
  3. ARTIFACTS  — blackdetect + freezedetect sweeps (WARN — may be intentional)
  4. LOUDNESS   — EBU R128 via ebur128: integrated LUFS, true peak, LRA;
                  optional delivery-target check (--target-lufs / --tp-ceiling)
  5. PERCEPTUAL — with --reference: VMAF (libvmaf), SSIM, PSNR. The reference
                  must match resolution (hard) and fps/duration (warn).

Exit codes:
  0 = pass (warnings may be printed — artifacts can be intentional; the caller judges)
  1 = FAIL (integrity / loudness-out-of-target / no video stream)
  2 = tool or usage error (missing file, unparseable input, reference resolution mismatch)

Examples:
  render_qc.py out.mp3 --reference master.mov
  render_qc.py out.mp4 --target-lufs -14            # streaming delivery check
  render_qc.py out.mp4 --json                        # machine-readable

Dependencies: ffmpeg + ffprobe on PATH (brew). Python 3 stdlib only.
"""

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path

TOOL_VERSION = "1.0"


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)


def fail_tool(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(2)


def ffprobe(path):
    r = run(["ffprobe", "-v", "error", "-print_format", "json",
             "-show_format", "-show_streams", str(path)])
    if r.returncode != 0:
        fail_tool(f"ffprobe failed on {path}: {r.stderr.strip()[:300]}")
    return json.loads(r.stdout)


def stream_of(probe, kind):
    for s in probe.get("streams", []):
        if s.get("codec_type") == kind:
            return s
    return None


def fps_value(stream):
    r = stream.get("avg_frame_rate") or stream.get("r_frame_rate") or "0/1"
    try:
        num, den = r.split("/")
        return float(num) / float(den) if float(den) else 0.0
    except Exception:
        return 0.0


def check_structure(path, report):
    probe = ffprobe(path)
    v = stream_of(probe, "video")
    a = stream_of(probe, "audio")
    fmt = probe.get("format", {})
    if v is None:
        report["fails"].append("no video stream")
    else:
        report["metrics"]["structure"] = {
            "video_codec": v.get("codec_name"),
            "resolution": f"{v.get('width')}x{v.get('height')}",
            "fps": round(fps_value(v), 3),
            "duration_s": round(float(v.get("duration") or fmt.get("duration") or 0), 3),
        }
    if a is None:
        report["warnings"].append("no audio stream (loudness checks skipped)")
    else:
        report["metrics"]["structure"].setdefault("audio", {})
        report["metrics"]["structure"]["audio"] = {
            "codec": a.get("codec_name"),
            "channels": a.get("channels"),
            "sample_rate": a.get("sample_rate"),
        }
    report["metrics"]["container"] = {
        "format": fmt.get("format_name"),
        "duration_s": round(float(fmt.get("duration") or 0), 3),
        "size_bytes": int(fmt.get("size") or 0),
        "bit_rate": int(fmt.get("bit_rate") or 0),
    }
    return probe


def check_integrity(path, report):
    r = run(["ffmpeg", "-v", "error", "-i", str(path), "-map", "0", "-f", "null", "-"])
    errs = [ln.strip() for ln in r.stderr.splitlines() if ln.strip()]
    if errs:
        report["fails"].append(f"decode errors ({len(errs)} line(s)): " + " | ".join(errs[:3]))
    report["metrics"]["decode_scan"] = {"error_lines": len(errs)}


def check_artifacts(path, report, black_min, freeze_min):
    r = run(["ffmpeg", "-hide_banner", "-i", str(path),
             "-vf", f"blackdetect=d={black_min}:pix_th=0.10", "-an", "-f", "null", "-"])
    blacks = re.findall(r"black_start:([\d.]+) black_end:([\d.]+)", r.stderr)
    if blacks:
        report["warnings"].append(
            f"black segments detected: {len(blacks)} (e.g. {blacks[0][0]}s-{blacks[0][1]}s) — intentional?")
    report["metrics"]["blackdetect"] = {"segments": len(blacks)}

    r = run(["ffmpeg", "-hide_banner", "-i", str(path),
             "-vf", f"freezedetect=n=0.0005:d={freeze_min}", "-an", "-f", "null", "-"])
    freezes = re.findall(r"freeze_start:([\d.]+)", r.stderr)
    if freezes:
        report["warnings"].append(
            f"frozen segments >= {freeze_min}s detected: {len(freezes)} (first at {freezes[0]}s) — intentional?")
    report["metrics"]["freezedetect"] = {"segments": len(freezes)}


def check_loudness(path, report, has_audio, target_lufs, tp_ceiling, tol):
    if not has_audio:
        return
    r = run(["ffmpeg", "-hide_banner", "-nostats", "-i", str(path),
             "-af", "ebur128=peak=true", "-f", "null", "-"])
    err = r.stderr
    i_matches = re.findall(r"^\s*I:\s+(-?\d+\.?\d*)\s+LUFS", err, re.M)
    pk_matches = re.findall(r"^\s*Peak:\s+(-?\d+\.?\d*)\s+dB", err, re.M)
    lra_matches = re.findall(r"^\s*LRA:\s+(-?\d+\.?\d*)\s+LU", err, re.M)
    if not i_matches:
        report["warnings"].append("loudness: could not parse ebur128 summary")
        return
    integrated = float(i_matches[-1])
    peak = float(pk_matches[-1]) if pk_matches else None
    lra = float(lra_matches[-1]) if lra_matches else None
    report["metrics"]["loudness"] = {
        "integrated_lufs": integrated,
        "true_peak_db": peak,
        "lra_lu": lra,
    }
    if target_lufs is not None:
        delta = integrated - target_lufs
        if abs(delta) <= tol:
            report["metrics"]["loudness"]["target_check"] = f"PASS (target {target_lufs}, delta {delta:+.2f} LU)"
        else:
            report["fails"].append(
                f"loudness off target: integrated {integrated:.1f} LUFS vs target {target_lufs} (delta {delta:+.2f} LU > {tol})")
    if tp_ceiling is not None and peak is not None:
        if peak > tp_ceiling:
            report["fails"].append(f"true peak {peak:.1f} dB exceeds ceiling {tp_ceiling} dB")
        else:
            report["metrics"]["loudness"]["true_peak_check"] = f"PASS (<= {tp_ceiling} dB)"


def check_perceptual(path, reference, report):
    ref_probe = ffprobe(reference)
    v_ref = stream_of(ref_probe, "video")
    v_main = stream_of(report["_probe"], "video")
    if v_ref is None or v_main is None:
        fail_tool("perceptual checks need a video stream in both files")
    if (v_ref.get("width"), v_ref.get("height")) != (v_main.get("width"), v_main.get("height")):
        fail_tool(f"reference resolution {v_ref.get('width')}x{v_ref.get('height')} != "
                  f"{v_main.get('width')}x{v_main.get('height')} — VMAF/SSIM/PSNR require a match")
    fps_r, fps_m = fps_value(v_ref), fps_value(v_main)
    if abs(fps_r - fps_m) > 0.01:
        report["warnings"].append(f"fps mismatch (ref {fps_r:.3f} vs {fps_m:.3f}) — scores computed over the overlap")
    dur_r = float(ref_probe.get("format", {}).get("duration") or 0)
    dur_m = float(report["_probe"].get("format", {}).get("duration") or 0)
    if abs(dur_r - dur_m) > 0.1:
        report["warnings"].append(f"duration mismatch (ref {dur_r:.2f}s vs {dur_m:.2f}s) — scores computed over the overlap")

    # VMAF
    r = run(["ffmpeg", "-hide_banner", "-i", str(path), "-i", str(reference),
             "-lavfi", "libvmaf", "-f", "null", "-"])
    m = re.findall(r"VMAF score:\s*([\d.]+)", r.stderr)
    if m:
        report["metrics"]["vmaf"] = float(m[-1])
    else:
        report["warnings"].append("VMAF: score not parsed — " + r.stderr.strip().splitlines()[-1][:120] if r.stderr.strip() else "VMAF: no output")

    # SSIM
    r = run(["ffmpeg", "-hide_banner", "-i", str(path), "-i", str(reference),
             "-lavfi", "ssim", "-f", "null", "-"])
    m = re.findall(r"All:([\d.]+)", r.stderr)
    if m:
        report["metrics"]["ssim_all"] = float(m[-1])
    else:
        report["warnings"].append("SSIM: score not parsed")

    # PSNR
    r = run(["ffmpeg", "-hide_banner", "-i", str(path), "-i", str(reference),
             "-lavfi", "psnr", "-f", "null", "-"])
    m = re.findall(r"average:([\d.]+)", r.stderr)
    if m:
        report["metrics"]["psnr_avg_db"] = float(m[-1])
    else:
        report["warnings"].append("PSNR: score not parsed")


def main():
    ap = argparse.ArgumentParser(description="perceptual + compliance QC for rendered video")
    ap.add_argument("render", type=Path, help="the rendered file to check")
    ap.add_argument("--reference", type=Path, default=None,
                    help="reference file for VMAF/SSIM/PSNR (resolution must match)")
    ap.add_argument("--target-lufs", type=float, default=None,
                    help="delivery target integrated loudness, e.g. -14 (enables the loudness gate)")
    ap.add_argument("--tp-ceiling", type=float, default=None,
                    help="true-peak ceiling in dB, e.g. -1.0 (enables the peak gate; default: report only)")
    ap.add_argument("--tolerance", type=float, default=1.0, help="LUFS tolerance vs target (default 1.0)")
    ap.add_argument("--black-min-dur", type=float, default=0.4, help="blackdetect min duration s (default 0.4)")
    ap.add_argument("--freeze-min-dur", type=float, default=3.0, help="freezedetect min duration s (default 3.0)")
    ap.add_argument("--json", action="store_true", help="machine-readable JSON output")
    args = ap.parse_args()

    for tool in ("ffmpeg", "ffprobe"):
        if shutil.which(tool) is None:
            fail_tool(f"{tool} not found on PATH")
    if not args.render.exists():
        fail_tool(f"render file not found: {args.render}")
    if args.reference and not args.reference.exists():
        fail_tool(f"reference file not found: {args.reference}")

    report = {"tool": f"render_qc.py v{TOOL_VERSION}", "file": str(args.render),
              "reference": str(args.reference) if args.reference else None,
              "checks": [], "metrics": {}, "warnings": [], "fails": []}

    report["_probe"] = check_structure(args.render, report)
    report["checks"].append("structure")
    check_integrity(args.render, report)
    report["checks"].append("integrity")
    has_audio = stream_of(report["_probe"], "audio") is not None
    check_artifacts(args.render, report, args.black_min_dur, args.freeze_min_dur)
    report["checks"].append("artifacts")
    check_loudness(args.render, report, has_audio, args.target_lufs, args.tp_ceiling, args.tolerance)
    report["checks"].append("loudness")
    if args.reference:
        check_perceptual(args.render, args.reference, report)
        report["checks"].append("perceptual")

    verdict = "FAIL" if report["fails"] else ("PASS (with warnings)" if report["warnings"] else "PASS")
    report["verdict"] = verdict
    del report["_probe"]

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(f"render_qc — {report['file']}")
        print(f"  checks   : {', '.join(report['checks'])}")
        struct = report["metrics"].get("structure", {})
        if struct:
            print(f"  video    : {struct.get('video_codec')} {struct.get('resolution')} @ {struct.get('fps')} fps, {struct.get('duration_s')}s")
            if "audio" in struct:
                a = struct["audio"]
                print(f"  audio    : {a.get('codec')} {a.get('channels')}ch @ {a.get('sample_rate')} Hz")
        cont = report["metrics"].get("container", {})
        print(f"  container: {cont.get('format')}, {cont.get('size_bytes', 0) / 1e6:.1f} MB")
        loud = report["metrics"].get("loudness")
        if loud:
            tp = f"{loud['true_peak_db']:.1f} dB" if loud.get("true_peak_db") is not None else "n/a"
            lra = f"{loud['lra_lu']:.1f} LU" if loud.get("lra_lu") is not None else "n/a"
            print(f"  loudness : I {loud['integrated_lufs']:.1f} LUFS | peak {tp} | LRA {lra}")
            if loud.get("target_check"):
                print(f"             target: {loud['target_check']}")
        for k in ("vmaf", "ssim_all", "psnr_avg_db"):
            if k in report["metrics"]:
                print(f"  {k:9s}: {report['metrics'][k]}")
        for w in report["warnings"]:
            print(f"  WARN : {w}")
        for f_ in report["fails"]:
            print(f"  FAIL : {f_}")
        print(f"  VERDICT: {verdict}")

    sys.exit(1 if report["fails"] else 0)


if __name__ == "__main__":
    main()
