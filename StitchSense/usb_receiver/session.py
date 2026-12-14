import argparse
import csv
import html
import json
import math
import statistics
from collections import deque
from pathlib import Path

import numpy as np
from gesture_recognition import (
    Pairer,
    angles,
    validate_wearing_profile,
    wearing_features,
)


class Collector:
    def __init__(self):
        self.samples = []
        self.errors = []

    def push(self, t, x):
        self.samples.append((t, x.copy()))

    def reset(self, reason):
        self.errors.append(reason)


def build(csv_path, events_path):
    events = [
        json.loads(line)
        for line in events_path.read_text().splitlines()
        if line.strip()
    ]
    start = next(e for e in events if e["event"] == "session_start")
    end = next((e for e in events if e["event"] == "session_end"), None)
    if start["mode"] != "wearing_calibration" or not end or end["phase"] != "completed":
        raise ValueError("Calibration not completed.")
    actions = [
        e for e in events if e.get("event") == "prompt" and e.get("phase") == "action"
    ]
    expected = ["left_shrug"] * 3 + ["right_shrug"] * 3 + ["both_shrug"] * 3
    if [a["gesture"] for a in actions] != expected:
        raise ValueError("Expected left, right and both shoulders, three times each.")
    c = Collector()
    p = Pairer(c)
    with csv_path.open() as handle:
        for row in csv.DictReader(handle):
            # The receiver may still append after calibration; read only the completed interval.
            if (
                row.get("device_ms")
                and float(row["device_ms"]) > end["estimated_device_ms"]
            ):
                break
            if (
                row.get("session_id") == start["session_id"]
                and start["host_unix_ms"]
                <= float(row["estimated_sample_host_ms"])
                < end["host_unix_ms"]
            ):
                p.feed(row)
    if c.errors:
        raise ValueError("Sensor data has gaps: " + ",".join(set(c.errors)))
    if len(c.samples) < 100:
        raise ValueError("Not enough sensor data.")
    t = np.array([v[0] for v in c.samples])
    x = np.array([v[1] for v in c.samples])
    trial_data = []
    baseline_end = actions[0]["estimated_device_ms"] / 1000
    b = (t >= baseline_end - 2) & (t < baseline_end - 0.1)
    if b.sum() < 60:
        raise ValueError("Not enough standing reference.")
    ref = np.median(x[b, :, :3], axis=0)
    bias = np.median(x[b, :, 3:], axis=0)
    if (
        np.max(np.linalg.norm(bias, axis=1)) > 10
        or np.max(np.percentile(np.linalg.norm(x[b, :, 3:] - bias, axis=2), 90, axis=0))
        > 8
        or np.max(np.percentile(angles(x[b, :, :3], ref), 95, axis=0)) > 1.5
    ):
        raise ValueError(
            "Stand still during the initial reference; please repeat calibration."
        )
    for a in actions:
        at = a["estimated_device_ms"] / 1000
        pre = (t >= at - 0.6) & (t < at - 0.1)
        local_bias = np.median(x[pre, :, 3:], axis=0)
        candidates = np.flatnonzero((t >= at) & (t < at + float(a["duration"]) - 0.65))
        speed = np.max(np.linalg.norm(x[:, :, 3:] - local_bias, axis=2), axis=1)
        onset = next((t[i] for i in candidates if np.all(speed[i : i + 3] >= 15)), None)
        if onset is None:
            raise ValueError(
                a["name"]
                + " "
                + str(a["trial"])
                + ": no clear rise; check shoulder contact."
            )
        view = (t >= onset - 0.7) & (t <= at + float(a["duration"]) + 0.8)
        tt = t[view] - onset
        xx = x[view]
        f = wearing_features(tt, xx, 0, float(tt[-1]))
        trial_data.append((a, tt, xx, f))
    single, measured = fit_shoulders(trial_data, ref, bilateral=False)
    bilateral, _ = fit_shoulders(trial_data, ref, bilateral=True)
    profile = {
        "schema": 1,
        "quality": "passed",
        "id": start["session_id"],
        "source_csv": str(csv_path),
        "source_events": str(events_path),
        **single,
        "bilateral": bilateral,
        "reference": ref.tolist(),
        "trials": [
            {
                "gesture": a["gesture"],
                "trial": a["trial"],
                "rise": f["projected_rise"].tolist(),
                "alignment": f["alignment"].tolist(),
            }
            for a, f in measured
        ],
        "scope": "This wearing only. Calibration quality is not recognition accuracy.",
    }
    return validate_wearing_profile(profile)


def fit_shoulders(trials, reference, bilateral):
    singles = ("left_shrug", "right_shrug")
    targets = ("both_shrug", "both_shrug") if bilateral else singles
    axes, alignment, amplitudes, thresholds = [], [], [], []
    for side, target in enumerate(targets):
        label = "Bilateral" if bilateral else ("Left", "Right")[side]
        vectors = np.array(
            [
                features["vectors"][side]
                for prompt, _, _, features in trials
                if prompt["gesture"] == target
            ]
        )
        lengths = np.linalg.norm(vectors, axis=1)
        if lengths.min() < 4:
            raise ValueError(label + " shoulder signal too weak.")
        directions = vectors / lengths[:, None]
        axis = np.median(directions, axis=0)
        norm = np.linalg.norm(axis)
        if norm < 1e-9:
            raise ValueError(label + " rise direction inconsistent.")
        axis /= norm
        consistency = float((directions @ axis).min())
        if consistency < 0.8 or lengths.max() / lengths.min() > 2.5:
            raise ValueError(
                label + " rise direction/amplitude inconsistent; check sensor fixation."
            )
        gravity = reference[side] / np.linalg.norm(reference[side])
        if np.linalg.norm(np.cross(axis, gravity)) < 0.3:
            raise ValueError(label + " posture reference unreliable.")
        axes.append(axis)
        alignment.append(max(0.5, consistency - 0.2))
        rises = np.sum(vectors * axis, axis=1)
        amplitudes.append(float(np.median(rises if bilateral else vectors @ axis)))
        other = singles[1 - side]
        cross = max(
            0,
            max(
                np.sum(features["vectors"][side] * axis)
                for prompt, _, _, features in trials
                if prompt["gesture"] == other
            ),
        )
        minimum = rises.min()
        threshold = max(3.0, 0.4 * minimum, 1.25 * cross)
        if minimum < 4 or threshold > 0.8 * minimum:
            raise ValueError(label + " signals overlap; check fixation.")
        thresholds.append(float(threshold))

    measured = []
    if not bilateral:
        for prompt, times, samples, _ in trials:
            features = wearing_features(times, samples, 0, float(times[-1]), axes)
            gesture = prompt["gesture"]
            sides = [0, 1] if gesture == "both_shrug" else [singles.index(gesture)]
            if len(sides) == 1:
                side = sides[0]
                if features["alignment"][side] < alignment[side]:
                    raise ValueError(
                        prompt["name"]
                        + ": direction differs from single-shoulder calibration."
                    )
            tolerance = max(5.0, np.max(features["posture_peak"][sides]) * 0.4)
            if np.any(features["end_angle"][sides] > tolerance):
                raise ValueError(
                    prompt["name"]
                    + ": return to a relaxed position between repetitions."
                )
            measured.append((prompt, features))
    return dict(
        axes=np.array(axes).tolist(),
        thresholds_deg=thresholds,
        amplitudes_deg=amplitudes,
        alignment_min=alignment,
    ), measured


COLORS = ["#2678ce", "#df7926"]


def read_session(csv_path, events_path):
    events = [
        json.loads(line)
        for line in Path(events_path).read_text().splitlines()
        if line.strip()
    ]
    start = next(e for e in events if e.get("event") == "session_start")
    end = next(
        e
        for e in events
        if e.get("event") == "session_end"
        and e.get("session_id") == start["session_id"]
    )
    if end.get("phase") != "completed":
        raise ValueError("Recording was not completed.")
    prompts = [
        e
        for e in events
        if e.get("event") == "prompt"
        and e.get("phase") == "action"
        and e.get("session_id") == start["session_id"]
    ]
    if not prompts:
        raise ValueError("No action prompts found.")
    samples = {a: [] for a in ["0x68", "0x69"]}
    hist = {a: deque(maxlen=7) for a in samples}
    previous = {}
    gaps = 0
    with Path(csv_path).open() as f:
        for row in csv.DictReader(f):
            if row.get("session_id") != start["session_id"]:
                continue
            t = float(row["estimated_sample_host_ms"]) / 1000
            if not start["host_unix_ms"] / 1000 <= t <= end["host_unix_ms"] / 1000:
                continue
            a = row["address"]
            if a not in samples:
                continue
            v = [float(row[k]) for k in ["ax_g", "ay_g", "az_g"]]
            seq = int(row["sequence"])
            if not all(math.isfinite(z) for z in [t, *v]):
                raise ValueError("Non-finite sensor data.")
            broken = int(row.get("missing_before", 0)) > 0
            if a in previous:
                pt, ps = previous[a]
                broken |= not (0 < t - pt <= 0.031 and (seq - ps) % 65536 == 1)
            if broken:
                hist[a].clear()
                gaps += 1
            previous[a] = (t, seq)
            hist[a].append(v)
            smooth = [sum(p[k] for p in hist[a]) / len(hist[a]) for k in range(3)]
            samples[a].append((t, smooth, broken))
    if not all(samples.values()):
        raise ValueError("Both sensor streams are required.")
    return start, end, prompts, samples, gaps


def angle(a, b):
    den = math.sqrt(sum(v * v for v in a) * sum(v * v for v in b))
    return (
        math.degrees(math.acos(max(-1, min(1, sum(x * y for x, y in zip(a, b)) / den))))
        if den > 1e-9
        else None
    )


def make_report(csv_path, events_path, output):
    start, end, prompts, samples, gaps = read_session(csv_path, events_path)
    panels = []
    largest = 10
    for p in prompts:
        at = p["host_unix_ms"] / 1000
        duration = float(p["duration"])
        series = []
        for a in samples:
            base = [v for t, v, _ in samples[a] if at - 0.6 <= t < at - 0.1]
            ref = (
                [statistics.median(v[k] for v in base) for k in range(3)]
                if len(base) >= 10
                else None
            )
            points = []
            for t, v, broken in samples[a]:
                if at - 0.5 <= t <= at + duration + 1:
                    y = angle(v, ref) if ref else None
                    if y is not None:
                        largest = max(largest, y)
                    points.append((t - at, y, broken))
            series.append(points)
        panels.append((p, series))
    ymax = math.ceil(largest / 10) * 10
    groups = list(dict.fromkeys(p["gesture"] for p in prompts))
    parts = []
    for g in groups:
        parts.append(
            "<section><h2>"
            + html.escape(g.replace("_", " ").title())
            + '</h2><div class="trials">'
        )
        for p, series in panels:
            if p["gesture"] != g:
                continue
            duration = float(p["duration"])
            left, right, top, bottom = 43, 322, 18, 180

            def xx(t):
                return left + (t + 0.5) / (duration + 1.5) * (right - left)

            def yy(y):
                return bottom - y / ymax * (bottom - top)

            svg = [
                f'<svg viewBox="0 0 340 220" role="img" aria-label="{html.escape(g)} trial {p["trial"]}">',
                f'<rect x="{xx(duration):.2f}" y="{top}" width="{right - xx(duration):.2f}" height="{bottom - top}" fill="#eff2f6"/>',
            ]
            for i in range(5):
                y = ymax * i / 4
                svg.append(
                    f'<path d="M{left},{yy(y)} H{right}" stroke="#e5e9ee"/><text x="38" y="{yy(y) + 4}" text-anchor="end">{y:g}</text>'
                )
            for sec in range(int(duration) + 2):
                svg.append(
                    f'<text x="{xx(sec)}" y="198" text-anchor="middle">{sec}</text>'
                )
            svg.append(
                f'<path d="M{xx(0)},{top} V{bottom}" stroke="#8b97a7" stroke-dasharray="4 4"/>'
            )
            for j, points in enumerate(series):
                commands = []
                pen = False
                for t, y, broken in points:
                    if y is None:
                        pen = False
                        continue
                    if broken:
                        pen = False
                    commands.append(f"{'L' if pen else 'M'}{xx(t):.2f},{yy(y):.2f}")
                    pen = True
                if commands:
                    svg.append(
                        f'<path d="{" ".join(commands)}" fill="none" stroke="{COLORS[j]}" stroke-width="2"/>'
                    )
                else:
                    svg.append(
                        f'<text x="60" y="{35 + j * 16}" fill="{COLORS[j]}">Insufficient baseline / data</text>'
                    )
            svg.append(
                '<text x="180" y="216" text-anchor="middle">Seconds from prompt</text></svg>'
            )
            parts.append(
                f"<article><h3>Trial {p['trial']}</h3>" + "".join(svg) + "</article>"
            )
        parts.append("</div></section>")
    title = Path(csv_path).stem
    doc = """<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>StitchSense — Recording review</title><style>
body{font:15px system-ui,sans-serif;color:#233046;background:#f7f9fc;margin:28px}h1{margin-bottom:8px}header p{color:#566377}section{margin:25px 0}h2{font-size:18px}h3{font-size:14px;margin:6px 0;text-align:center}.trials{display:flex;gap:10px;overflow-x:auto;padding-bottom:8px}article{background:white;border:1px solid #e2e7ee;border-radius:10px;flex:1 0 250px;max-width:450px;padding:8px}svg{width:100%;display:block}svg text{font:11px system-ui;fill:#657084}.legend{display:flex;gap:24px}.note{font-size:13px;color:#566377}button{padding:8px 15px;border:1px solid #ccd5df;border-radius:8px;background:white;cursor:pointer}@media print{body{margin:5px}button{display:none}.trials{overflow:visible}article{flex-basis:0;min-width:0}section{break-inside:avoid}}
</style><header><h1>Recording complete</h1>"""
    doc += f"<p>{html.escape(title)} · {len(prompts)} prompted actions · {(end['host_unix_ms'] - start['host_unix_ms']) / 1000:.1f} seconds · {gaps} detected stream gaps</p>"
    doc += '<div class="legend"><b style="color:#2678ce">Left sensor · 0x68</b><b style="color:#df7926">Right sensor · 0x69</b></div><p class="note">Y: sensor tilt change (degrees), same scale throughout. Dashed line: prompt. Shading: scheduled rest.<br>Relative to each trial’s pre-prompt posture; seven-sample smoothing. Acceleration includes motion effects, so this is not anatomical shoulder angle. Labels describe requested actions, not verified recognition. All recorded trials are shown.</p><button onclick="window.print()">Print / Save PDF</button></header>'
    doc += "".join(parts) + "</html>"
    output = Path(output)
    temp = output.with_suffix(output.suffix + ".tmp")
    temp.write_text(doc)
    temp.replace(output)
    return {"actions": len(prompts), "gaps": gaps, "output": str(output)}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("calibrate", "plot"))
    parser.add_argument("--csv", type=Path, required=True)
    parser.add_argument("--events", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if args.command == "plot":
        try:
            print(json.dumps(make_report(args.csv, args.events, args.output)))
        except (ValueError, KeyError, StopIteration, OSError) as exc:
            parser.exit(1, f"Chart failed: {exc}\n")
        return
    try:
        profile = build(args.csv, args.events)
        tmp = args.output.with_suffix(".tmp")
        tmp.write_text(json.dumps(profile, indent=2))
        tmp.replace(args.output)
        print("Calibration passed. Reference saved for this wearing.")
    except (ValueError, KeyError, StopIteration, IndexError) as e:
        print("Calibration not accepted: " + str(e))
        raise SystemExit(2)


if __name__ == "__main__":
    main()
