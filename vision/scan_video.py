#!/usr/bin/env python3
"""scan_video.py — batch face scan of a video at native resolution.

The batch layer over face_probe.py: scene cuts + interval sampling, ffmpeg
frame extraction at native resolution, tiled YuNet detection + SFace
identity embeddings (face_probe.yunet_faces), greedy identity clustering
across frames, and one JSON timeline out. Use the JSON + representative
crops as the face-level input Muse Glimmer never sees at 8K — its native
video pass downscales every frame to <=896x896 (see Splash 1.9.0 docs/api.md).

Run it with the venv built by vision/install-vision.sh (Python 3.12):
    <venv>/bin/python vision/scan_video.py --video master.mov
    <venv>/bin/python vision/scan_video.py --video master.mov --interval 5 --no-cuts
    <venv>/bin/python vision/scan_video.py --video master.mov --workers 4 --mouths --save-crops

Detection works at native resolution in tiles, exactly as in face_probe.py
rule 1/2: no detector finds faces on a downscaled wide shot. SFace identity
clustering uses the 0.363 cosine threshold measured on real footage
(face_probe.py header) — a distinct-people count is an estimate, not a census.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from concurrent.futures import ProcessPoolExecutor
from datetime import datetime

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import cv2
import numpy as np

import face_probe as fp


def fail(msg, code=1):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(code)


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def probe_video(video):
    """ffprobe -> {duration, fps, width, height}; hard fail if unusable."""
    if not shutil.which("ffprobe"):
        fail("ffprobe not found on PATH (install ffmpeg)")
    r = run(["ffprobe", "-v", "quiet", "-print_format", "json", "-show_format",
             "-show_streams", video])
    if r.returncode != 0:
        fail(f"ffprobe could not read {video}: {r.stderr.strip()[:300]}")
    try:
        meta = json.loads(r.stdout)
        vs = next((s for s in meta["streams"] if s.get("codec_type") == "video"), None)
        if vs is None:
            fail(f"no video stream in {video}")
        return {
            "duration": float(meta["format"]["duration"]),
            "fps": float(vs["avg_frame_rate"].split("/")[0]) / float(vs["avg_frame_rate"].split("/")[1]),
            "width": int(vs["width"]), "height": int(vs["height"]),
            "codec": vs.get("codec_name"),
        }
    except Exception as exc:  # noqa: BLE001
        fail(f"could not parse ffprobe output for {video}: {exc}")


def detect_cuts(video, threshold=27.0):
    """scenedetect ContentDetector cut times; returns [] on any failure."""
    try:
        from scenedetect import ContentDetector, SceneManager, open_video
    except ImportError:
        print("note: scenedetect not installed — interval sampling only", file=sys.stderr)
        return []
    try:
        sm = SceneManager()
        sm.add_detector(ContentDetector(threshold=threshold))
        sm.detect_scenes(open_video(video))
        return [round(t.get_seconds(), 3) for t, _ in sm.get_scene_list()]
    except Exception as exc:  # noqa: BLE001
        print(f"note: scene detection failed ({exc}) — interval sampling only", file=sys.stderr)
        return []


def plan_timestamps(info, start, end, interval, use_cuts, video):
    end = info["duration"] if end is None else min(end, info["duration"])
    stamps = set()
    t = start
    while t < end - 1e-9:  # end-exclusive: a frame at exactly EOF does not exist
        stamps.add(round(t, 3))
        t += interval
    if use_cuts:
        for cut in detect_cuts(video):
            if start <= cut <= end:
                stamps.add(round(cut, 3))
    return sorted(stamps)


def extract_frame(video, ts, out_path):
    if os.path.exists(out_path):
        return True
    # -ss before -i: input seeking decodes forward to the exact timestamp.
    r = run(["ffmpeg", "-v", "error", "-ss", f"{ts:.3f}", "-i", video,
             "-frames:v", "1", "-q:v", "2", "-y", out_path])
    return r.returncode == 0 and os.path.exists(out_path)


def parse_grid(spec, w, h):
    if spec == "auto":
        return fp.auto_grid(w, h)
    try:
        cols, rows = (int(v) for v in spec.lower().split("x"))
        return max(1, cols), max(1, rows)
    except ValueError:
        fail(f"--tile {spec!r} must be 'auto' or WxH (e.g. 4x3)", 2)


def _process_one(job):
    """Worker: one extracted frame -> serializable face records."""
    frame_path, ts, cfg = job
    frame = cv2.imread(frame_path, cv2.IMREAD_COLOR)
    if frame is None:
        return {"timestamp": ts, "error": "unreadable frame", "faces": []}
    h, w = frame.shape[:2]
    grid = parse_grid(cfg["tile"], w, h)
    faces, raw, elapsed = fp.yunet_faces(
        frame, grid, cfg["det_path"],
        None if cfg["no_embeddings"] else cfg["recog_path"],
        cfg["score_threshold"])
    if cfg["mouths"] and faces:
        fp.measure_mouths(frame, faces, cfg["landmark_path"],
                          cfg["crop_margin"], cfg["max_crops"])
    out_faces = []
    for f in faces:
        rec = {"bbox": f["bbox"], "det_score": f["det_score"],
               "identity": None}
        if "mouth" in f:
            m = f["mouth"]
            rec["mouth"] = {k: m[k] for k in
                            ("landmarks", "jawOpen", "mouthPucker", "geo_open_ratio",
                             "skipped") if k in m}
        vec = f.get("_embedding")
        rec["_embedding"] = vec.tolist() if vec is not None else None
        out_faces.append(rec)
    return {"timestamp": ts, "frame": frame_path, "width": w, "height": h,
            "raw_detections": raw, "detect_s": round(elapsed, 3),
            "faces": out_faces}


def cluster_identities(frames, threshold):
    """Greedy chronological centroid clustering on SFace embeddings.

    Returns (identity_id per face, identities summary). Faces without an
    embedding keep identity=None. Centroids are running means, renormalized.
    """
    clusters = []  # {"centroid": np.ndarray, "first": ts, "last": ts, "faces": n, "frames": set, "best": (score, ts)}
    next_id = 1
    for fr in frames:
        for face in fr["faces"]:
            vec = face.pop("_embedding", None)
            if vec is None:
                face["identity"] = None
                continue
            v = np.asarray(vec, dtype=np.float64)
            norm = np.linalg.norm(v)
            if norm == 0:
                face["identity"] = None
                continue
            v /= norm
            best, best_sim = None, threshold
            for c in clusters:
                sim = float(np.dot(v, c["centroid"]))
                if sim > best_sim:
                    best, best_sim = c, sim
            if best is None:
                best = {"id": f"person_{next_id:03d}", "centroid": v.copy(),
                        "first": fr["timestamp"], "last": fr["timestamp"],
                        "faces": 0, "frames": set(), "best": (face["det_score"], fr["timestamp"])}
                next_id += 1
                clusters.append(best)
            best["centroid"] = best["centroid"] + v
            best["centroid"] /= np.linalg.norm(best["centroid"])
            best["last"] = fr["timestamp"]
            best["faces"] += 1
            best["frames"].add(fr["timestamp"])
            if face["det_score"] > best["best"][0]:
                best["best"] = (face["det_score"], fr["timestamp"])
            face["identity"] = best["id"]
    summary = [{
        "id": c["id"], "first_seen": c["first"], "last_seen": c["last"],
        "frame_count": len(c["frames"]), "face_count": c["faces"],
        "best_det_score": c["best"][0], "best_timestamp": c["best"][1],
    } for c in clusters]
    return summary


def save_crops(frame_path, ts, faces, out_dir, margin, all_crops, best_map=None):
    """Write native-res crops. With all_crops: every face; else only the
    best-scoring face of each identity, taken from its best_timestamp frame
    (from the clustering summary). Faces without embeddings (identity None)
    are saved every time — they are unclustered individuals."""
    frame = cv2.imread(frame_path, cv2.IMREAD_COLOR)
    if frame is None:
        return
    h, w = frame.shape[:2]
    if not all_crops and best_map is not None:
        faces = [f for f in faces if f["identity"] is None or best_map.get(f["identity"]) == ts]
        if faces and any(f["identity"] is not None for f in faces):
            # one per identity in this frame: the highest det_score
            seen, kept = set(), []
            for f in sorted(faces, key=lambda f: -f["det_score"]):
                if f["identity"] is not None and f["identity"] in seen:
                    continue
                seen.add(f["identity"]); kept.append(f)
            faces = kept
    for idx, face in enumerate(faces):
        x0, y0, x1, y1 = face["bbox"]
        half = (margin / 2.0) * max(x1 - x0, y1 - y0)
        cx0, cy0 = int(max(0, (x0 + x1) / 2 - half)), int(max(0, (y0 + y1) / 2 - half))
        cx1, cy1 = int(min(w, (x0 + x1) / 2 + half)), int(min(h, (y0 + y1) / 2 + half))
        if cx1 - cx0 < 16 or cy1 - cy0 < 16:
            continue
        name = face["identity"] or "anon"
        cv2.imwrite(os.path.join(out_dir, f"{name}_{ts:.3f}_{idx}.png"),
                    frame[cy0:cy1, cx0:cx1])


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--video", required=True)
    ap.add_argument("--out", help="output dir (default: ./scan-<stem>)")
    ap.add_argument("--interval", type=float, default=2.0,
                    help="seconds between samples (default 2.0, Muse's video rate)")
    ap.add_argument("--cuts", dest="cuts", action="store_true", default=True,
                    help="add scene-cut timestamps (default: on)")
    ap.add_argument("--no-cuts", dest="cuts", action="store_false")
    ap.add_argument("--start", type=float, default=0.0)
    ap.add_argument("--end", type=float, help="stop at this second (default: EOF)")
    ap.add_argument("--tile", default="auto", help="'auto' or WxH, as face_probe.py")
    ap.add_argument("--score-threshold", type=float, default=0.5)
    ap.add_argument("--no-embeddings", action="store_true",
                    help="detection only, no identity clustering")
    ap.add_argument("--mouths", action="store_true",
                    help="run MediaPipe landmarks/jawOpen per face (slower)")
    ap.add_argument("--max-crops", type=int, default=0,
                    help="cap stage-2 crops per frame (0 = every face)")
    ap.add_argument("--crop-margin", type=float, default=1.6)
    ap.add_argument("--cluster-threshold", type=float, default=0.363,
                    help="SFace cosine threshold for same-person clustering")
    ap.add_argument("--workers", type=int, default=1, help="parallel frame workers")
    ap.add_argument("--save-crops", action="store_true",
                    help="one representative native-res crop per identity")
    ap.add_argument("--save-all-crops", action="store_true",
                    help="native-res crop for every detected face")
    ap.add_argument("--save-embeddings", help="write all embeddings to this .npz")
    ap.add_argument("--keep-frames", action="store_true",
                    help="keep extracted frames/ (default: delete after processing)")
    ap.add_argument("--models", default=os.environ.get("VISION_MODELS",
                    os.path.expanduser("~/resolve-vision-models")))
    ap.add_argument("--dry-run", action="store_true",
                    help="print the sampling plan and exit")
    args = ap.parse_args()

    if not os.path.isfile(args.video):
        fail(f"video not found: {args.video}", 2)
    if not shutil.which("ffmpeg"):
        fail("ffmpeg not found on PATH")
    if args.interval <= 0:
        fail("--interval must be positive", 2)
    det_path = os.path.join(args.models, fp.DET_MODEL)
    recog_path = os.path.join(args.models, fp.RECOG_MODEL)
    landmark_path = os.path.join(args.models, "face_landmarker.task")
    for label, p in (("detector", det_path), ("recognizer", recog_path),
                     ("landmarker", landmark_path)):
        if not os.path.isfile(p):
            fail(f"{label} model missing: {p} (see vision/install-vision.sh)")

    info = probe_video(args.video)
    parse_grid(args.tile, info["width"], info["height"])  # validate early
    stamps = plan_timestamps(info, args.start, args.end, args.interval,
                             args.cuts, args.video)
    if args.dry_run:
        print(f"{args.video}: {info['width']}x{info['height']} {info['fps']:.2f} fps, "
              f"{info['duration']:.1f}s, {info['codec']}")
        print(f"plan: {len(stamps)} samples (interval {args.interval}s"
              f"{', + scene cuts' if args.cuts else ''})")
        print("first/last:", stamps[:5], "...", stamps[-3:] if len(stamps) > 5 else "")
        return 0

    out_dir = args.out or f"./scan-{os.path.splitext(os.path.basename(args.video))[0]}"
    frames_dir = os.path.join(out_dir, "frames")
    os.makedirs(frames_dir, exist_ok=True)
    cfg = {"tile": args.tile, "det_path": det_path, "recog_path": recog_path,
           "landmark_path": landmark_path, "score_threshold": args.score_threshold,
           "no_embeddings": args.no_embeddings, "mouths": args.mouths,
           "max_crops": args.max_crops, "crop_margin": args.crop_margin}

    t0 = time.perf_counter()
    jobs = []
    for i, ts in enumerate(stamps):
        path = os.path.join(frames_dir, f"frame_{i:06d}_{ts:.3f}.png")
        if extract_frame(args.video, ts, path):
            jobs.append((path, ts, cfg))
        else:
            print(f"warning: frame extraction failed at {ts}s", file=sys.stderr)
    print(f"extracted {len(jobs)}/{len(stamps)} frames")

    if args.workers > 1 and len(jobs) > 1:
        with ProcessPoolExecutor(max_workers=args.workers) as ex:
            frames = list(ex.map(_process_one, jobs))
    else:
        frames = [_process_one(j) for j in jobs]
    frames.sort(key=lambda r: r["timestamp"])

    # Save embeddings BEFORE clustering pops them off the face records.
    if args.save_embeddings:
        vecs, meta = [], []
        for fr in frames:
            for f in fr["faces"]:
                if f.get("_embedding"):
                    vecs.append(f["_embedding"])
                    meta.append({"timestamp": fr["timestamp"], "identity": f["identity"],
                                 "bbox": f["bbox"], "det_score": f["det_score"]})
        np.savez(args.save_embeddings, embeddings=np.array(vecs, dtype=np.float32),
                 meta=np.array([json.dumps(m) for m in meta]))

    identities = []
    if not args.no_embeddings:
        identities = cluster_identities(frames, args.cluster_threshold)

    if args.save_crops or args.save_all_crops:
        crops_dir = os.path.join(out_dir, "crops")
        os.makedirs(crops_dir, exist_ok=True)
        best_map = {i["id"]: i["best_timestamp"] for i in identities} if not args.save_all_crops else None
        for fr in frames:
            if fr.get("faces"):
                save_crops(fr["frame"], fr["timestamp"], fr["faces"], crops_dir,
                           args.crop_margin, args.save_all_crops, best_map)

    result = {
        "video": os.path.abspath(args.video),
        "info": info,
        "params": {k: getattr(args, k) for k in
                   ("interval", "cuts", "start", "end", "tile", "score_threshold",
                    "no_embeddings", "mouths", "cluster_threshold", "workers")},
        "identities": identities,
        "frames": frames,
        "elapsed_s": round(time.perf_counter() - t0, 2),
    }
    out_path = os.path.join(out_dir, "scan.json")
    with open(out_path, "w") as fh:
        json.dump(result, fh, indent=1)
    if not args.keep_frames:
        shutil.rmtree(frames_dir, ignore_errors=True)
    total_faces = sum(len(fr.get("faces", [])) for fr in frames)
    print(f"done in {result['elapsed_s']}s: {len(frames)} frames, {total_faces} faces, "
          f"{len(identities)} identities -> {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
