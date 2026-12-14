import argparse
import csv
import json
import os
import signal
import time
from collections import deque
from pathlib import Path

import numpy as np

PARAMETERS = {
    "reference_start_s": -0.6,
    "reference_end_s": -0.1,
    "hold_start_s": 0.8,
    "hold_end_s": 1.8,
}

STREAM_PARAMETERS = {
    "minimum_observation_s": 1.0,
    "warmup_seconds": 2.0,
    "quiet_seconds": 1.2,
    "trigger_speed_dps": 15.0,
    "trigger_samples": 3,
    "quiet_speed_dps": 8.0,
    "baseline_jitter_deg": 1.5,
    "return_tolerance_deg": 1.5,
    "rearm_seconds": 0.6,
    "short_rearm_seconds": 0.3,
    "hold_rearm_seconds": 0.3,
    "unresolved_recovery_after_s": 3.0,
    "release_filter_s": 0.12,
    "release_fraction": 0.5,
    "release_min_drop_deg": 1.5,
    "release_rest_margin_deg": 6.0,
    "early_check_interval_s": 0.1,
    "early_stability_s": 0.1,
    "minimum_result_interval_s": 1.7,
    "max_interval_s": 0.03,
    "decision_delay_s": 2.9,
}

NAMES = {
    "both_shrug": "双肩",
    "both_hold": "双肩保持",
    "left_shrug": "左肩",
    "left_hold": "左肩保持",
    "right_shrug": "右肩",
    "right_hold": "右肩保持",
    "unresolved": "未判定",
}

KEYS = ["ax_g", "ay_g", "az_g", "gx_dps", "gy_dps", "gz_dps"]


def directions(a):
    return a / np.maximum(np.linalg.norm(a, axis=-1, keepdims=True), 1e-9)


def angles(a, b):
    return np.degrees(
        np.arccos(np.clip(np.sum(directions(a) * directions(b), axis=-1), -1, 1))
    )


class HoldRelease:
    """Confirm lowering relative to the observed raise, including a late rise.

    The old spherical distance-to-neutral gate could stay latched after a
    small change in resting orientation. Track signed tilt along each raised
    shoulder's direction instead; require a substantial drop and a nearby
    resting pose. Both shoulders must lower for a bilateral hold. Stationary
    holds, elapsed time, and motion on the other shoulder cannot unlock it.
    """

    def __init__(self, reference, held, sensors):
        self.reference = directions(reference)
        held = directions(held)
        self.axis = directions(
            held - np.sum(held * self.reference, axis=1)[:, None] * self.reference
        )
        self.sensors = sensors
        self.peak = angles(held, self.reference)
        self.recent = deque()

    def update(self, t, accel):
        p = STREAM_PARAMETERS
        gravity = directions(accel)
        tilt = np.degrees(
            np.arctan2(
                np.sum(gravity * self.axis, axis=1),
                np.sum(gravity * self.reference, axis=1),
            )
        )
        self.recent.append((t, tilt))
        while self.recent and self.recent[0][0] < t - p["release_filter_s"] - 1e-8:
            self.recent.popleft()
        if t - self.recent[0][0] < p["release_filter_s"] - 0.021:
            return False
        # A single bad acceleration sample must not set a new raised peak.
        self.peak = np.maximum(
            self.peak, np.median([z[1] for z in self.recent], axis=0)
        )
        displacement = angles(gravity, self.reference)
        returned = []
        for j in self.sensors:
            if self.peak[j] < 2.0:
                # Weak holds still need an observed drop; merely being near
                # the old neutral angle must never unlock a stationary hold.
                drop = max(0.5, p["release_fraction"] * self.peak[j])
                returned.append(
                    displacement[j] <= p["return_tolerance_deg"]
                    and tilt[j] <= self.peak[j] - drop
                )
            else:
                drop = max(
                    p["release_min_drop_deg"], p["release_fraction"] * self.peak[j]
                )
                returned.append(
                    tilt[j] <= self.peak[j] - drop
                    and displacement[j]
                    <= max(p["release_rest_margin_deg"], 0.65 * self.peak[j])
                )
        return all(returned)


def wearing_features(t, x, onset=0.0, observation_end_s=None, axes=None):
    t, x = np.asarray(t, dtype=float), np.asarray(x, dtype=float)
    end = float(t[-1]) if observation_end_s is None else observation_end_s
    if (
        x.shape != (len(t), 2, 6)
        or not np.isfinite(x).all()
        or not np.isfinite(t).all()
    ):
        raise ValueError("invalid_samples")
    b = (t >= onset - 0.6) & (t < onset - 0.1)
    early = (t >= onset) & (t < onset + 0.65) & (t <= end)
    active = (t >= onset) & (t <= end)
    if b.sum() < 20 or early.sum() < 20 or not active.any():
        raise ValueError("insufficient_reference")
    ref = np.median(x[b, :, :3], axis=0)
    bias = np.median(x[b, :, 3:], axis=0)
    gyro = x[:, :, 3:] - bias
    dt = np.diff(t, prepend=t[0])
    if np.any(dt[1:] <= 0) or np.max(dt[1:]) > 0.031:
        raise ValueError("sample_gap")
    trajectory = np.cumsum(gyro[early] * dt[early, None, None], axis=0)
    vectors = np.array(
        [
            trajectory[np.argmax(np.linalg.norm(trajectory[:, j], axis=1)), j]
            for j in range(2)
        ]
    )
    f = {
        "vectors": vectors,
        "reference": ref,
        "bias": bias,
        "baseline_jitter": np.percentile(angles(x[b, :, :3], ref), 95, axis=0),
    }
    if axes is None:
        return f
    axes = np.asarray(axes)
    signed = np.sum(vectors * axes, axis=1)
    alignment = signed / np.maximum(np.linalg.norm(vectors, axis=1), 0.1)
    # Signed rotation of measured gravity around this wear's calibrated axis.
    unit = ref / np.linalg.norm(ref, axis=1, keepdims=True)
    a = x[:, :, :3] / np.maximum(
        np.linalg.norm(x[:, :, :3], axis=2, keepdims=True), 0.1
    )
    rp = unit - np.sum(unit * axes, axis=1, keepdims=True) * axes
    ap = a - np.sum(a * axes, axis=2, keepdims=True) * axes
    signed_angle = np.degrees(
        np.arctan2(np.sum(np.cross(ap, rp) * axes, axis=2), np.sum(ap * rp, axis=2))
    )
    late = (t >= end - 0.12) & (t <= end)
    hold = (t >= onset + 0.8) & (t < onset + 1.8) & (t <= end)
    f.update(
        projected_rise=signed,
        alignment=alignment,
        posture_peak=np.maximum(np.percentile(signed_angle[early], 95, axis=0), 0),
        end_posture=np.median(signed_angle[late], axis=0),
        hold_posture=np.median(signed_angle[hold], axis=0)
        if hold.sum() >= 20
        else np.zeros(2),
        quiet_speed=np.max(np.linalg.norm(gyro[late], axis=2), axis=0),
        end_angle=np.max(angles(x[late, :, :3], ref), axis=0),
        tilt95=np.percentile(angles(x[active, :, :3], ref), 95, axis=0),
    )
    return f


def validate_wearing_profile(profile):
    if profile.get("schema") != 1 or profile.get("quality") != "passed":
        raise ValueError("invalid_profile")
    axes = np.asarray(profile.get("axes"), dtype=float)
    if (
        axes.shape != (2, 3)
        or not np.isfinite(axes).all()
        or not np.allclose(np.linalg.norm(axes, axis=1), 1, atol=0.001)
    ):
        raise ValueError("invalid_axes")
    for key in ["thresholds_deg", "amplitudes_deg", "alignment_min"]:
        v = np.asarray(profile.get(key), dtype=float)
        if v.shape != (2,) or not np.isfinite(v).all() or np.any(v <= 0):
            raise ValueError("invalid_" + key)
    if np.any(
        np.array(profile["thresholds_deg"]) >= np.array(profile["amplitudes_deg"])
    ):
        raise ValueError("invalid_thresholds")
    if np.any(np.array(profile["alignment_min"]) > 1):
        raise ValueError("invalid_alignment")
    ref = np.asarray(profile.get("reference"), dtype=float)
    if (
        ref.shape != (2, 3)
        or not np.isfinite(ref).all()
        or np.any(np.linalg.norm(ref, axis=1) < 0.1)
    ):
        raise ValueError("invalid_reference")
    if "bilateral" in profile:
        validate_wearing_profile(
            {
                "schema": 1,
                "quality": "passed",
                "reference": profile["reference"],
                **profile["bilateral"],
            }
        )
    return profile


def classify_wearing(t, x, profile, observation_end_s):
    early = observation_end_s < STREAM_PARAMETERS["decision_delay_s"]

    def reject(reason):
        return None if early else {"prediction": "unresolved", "reason": reason}

    try:
        f = wearing_features(t, x, 0, observation_end_s, profile["axes"])
    except ValueError as e:
        return reject(str(e))
    active = f["projected_rise"] >= np.array(profile["thresholds_deg"])
    bilateral = profile.get("bilateral")
    if bilateral:
        bf = wearing_features(t, x, 0, observation_end_s, bilateral["axes"])
        both_active = bf["projected_rise"] >= np.array(bilateral["thresholds_deg"])
        both_aligned = bf["alignment"] >= np.array(bilateral["alignment_min"])
        if both_active.all() and both_aligned.all():
            f = bf
            active = np.array([True, True])
            side = "both"
        else:
            # Never turn a failed bilateral direction check into a single command.
            if active.sum() != 1:
                return reject("ambiguous_shoulder_pattern")
            j = int(np.flatnonzero(active)[0])
            other = 1 - j
            if both_active[other]:
                return reject("ambiguous_bilateral_movement")
            if f["alignment"][j] < profile["alignment_min"][j]:
                return reject("wearing_direction_mismatch")
            side = "left" if j == 0 else "right"
    else:
        if not active.any():
            return reject("below_wearing_thresholds")
        if np.any(f["alignment"][active] < np.array(profile["alignment_min"])[active]):
            return reject("wearing_direction_mismatch")
        side = "both" if active.all() else "left" if active[0] else "right"
    js = np.flatnonzero(active)
    if np.min(f["tilt95"]) > 45:
        return reject("large_bilateral_tilt")
    peak = np.maximum(f["posture_peak"], 1)
    returned = np.all(f["end_angle"][js] <= np.maximum(3.0, peak[js] * 0.3))
    quiet = np.all(f["quiet_speed"][js] <= 10.0)
    held = (f["hold_posture"] >= np.maximum(2.0, peak * 0.4)) & (
        f["end_posture"] >= np.maximum(2.0, peak * 0.4)
    )
    if returned and quiet:
        kind = "shrug"
    elif observation_end_s >= 1.9 and quiet and np.all(held[js]):
        kind = "hold"
    else:
        return reject("wearing_duration_unclear")
    return {
        "prediction": side + "_" + kind,
        "side": side,
        "onset_s": 0.0,
        "wearing_profile_id": profile["id"],
        "wearing_evidence": {
            k: f[k].tolist()
            for k in [
                "projected_rise",
                "alignment",
                "posture_peak",
                "hold_posture",
                "end_posture",
                "tilt95",
            ]
        },
    }


class Detector:
    def __init__(self, wearing_profile, callback=None):
        self.wearing_profile = validate_wearing_profile(wearing_profile)
        self.callback = callback or (lambda e: None)
        self.total = 0
        self.last_result = None
        self.reset("starting")

    def reset(self, reason):
        self.generation = getattr(self, "generation", 0) + 1
        self.history = deque(maxlen=400)
        self.phase = "warming"
        self.reason = reason
        self.bias = None
        self.reference = None
        self.trigger = None
        self.above = 0
        self.quiet_since = None
        self.last_t = None
        self.release_sensor = None
        self.held_angle = None
        self.short_return = False
        self.hold_release = None
        self.release_started = None
        self.early_candidate = None
        self.early_since = None
        self.early_checked = None
        self.last_emission_device_s = None

    def rearm(self, t, quiet_samples, recovered=False):
        self.bias = np.median(quiet_samples[:, :, 3:], axis=0)
        self.reference = np.median(quiet_samples[:, :, :3], axis=0)
        self.phase = "ready"
        self.above = 0
        self.trigger = None
        self.quiet_since = None
        self.release_started = None
        self.reason = "unresolved_recovery" if recovered else ""
        self.hold_release = None
        if recovered:
            self.generation += 1
            self.callback(
                {
                    "event": "recovery",
                    "device_s": t,
                    "generation": self.generation,
                    "reason": self.reason,
                }
            )
        self.callback({"event": "ready", "device_s": t})

    def recover_unresolved(self, t):
        p = STREAM_PARAMETERS
        if (
            self.last_result["prediction"] != "unresolved"
            or t - self.release_started < p["unresolved_recovery_after_s"]
        ):
            return
        self.reason = "unresolved_waiting_for_rest"
        recent = [z for z in self.history if z[0] >= t - p["quiet_seconds"]]
        if not recent or t - recent[0][0] < p["quiet_seconds"] - 0.021:
            return
        xx = np.array([z[1] for z in recent])
        bias = np.median(xx[:, :, 3:], axis=0)
        ref = np.median(xx[:, :, :3], axis=0)

        speed = np.linalg.norm(xx[:, :, 3:] - self.bias, axis=2)
        jitter = np.percentile(angles(xx[:, :, :3], ref), 95, axis=0)
        if (
            np.max(np.linalg.norm(bias, axis=1)) <= 10
            and np.max(np.percentile(speed, 90, axis=0)) <= p["quiet_speed_dps"]
            and np.max(jitter) <= p["baseline_jitter_deg"]
        ):
            self.rearm(t, xx, recovered=True)

    def push(self, t, x):
        if not np.isfinite(x).all() or np.min(np.linalg.norm(x[:, :3], axis=1)) < 0.1:
            self.reset("invalid_sample")
            return
        if self.last_t is not None and (
            t <= self.last_t or t - self.last_t > STREAM_PARAMETERS["max_interval_s"]
        ):
            self.reset("data_gap")
        self.last_t = t
        self.history.append((t, np.array(x, copy=True)))
        p = STREAM_PARAMETERS
        if self.phase == "warming":
            if t - self.history[0][0] < p["warmup_seconds"]:
                return
            xx = np.array(
                [z[1] for z in self.history if z[0] >= t - p["quiet_seconds"]]
            )
            bias = np.median(xx[:, :, 3:], axis=0)
            ref = np.median(xx[:, :, :3], axis=0)
            speed = np.linalg.norm(xx[:, :, 3:] - bias, axis=2)
            jitter = np.percentile(angles(xx[:, :, :3], ref), 95, axis=0)
            if (
                np.max(np.linalg.norm(bias, axis=1)) <= 10
                and np.max(np.percentile(speed, 90, axis=0)) <= p["quiet_speed_dps"]
                and np.max(jitter) <= p["baseline_jitter_deg"]
            ):
                self.bias = bias
                self.reference = ref
                self.phase = "ready"
                self.reason = ""
                self.callback({"event": "ready", "device_s": t})
            return
        if self.phase == "ready":
            speed = float(np.max(np.linalg.norm(x[:, 3:] - self.bias, axis=1)))
            self.above = self.above + 1 if speed >= p["trigger_speed_dps"] else 0
            if self.above >= p["trigger_samples"]:
                self.trigger = t - (p["trigger_samples"] - 1) / 50
                self.phase = "collecting"
                self.quiet_since = None
                self.reason = ""
                self.early_candidate = None
                self.early_since = None
                self.early_checked = None
                self.callback({"event": "motion_start", "device_s": self.trigger})
            return
        if self.phase == "collecting":
            elapsed = t - self.trigger
            if elapsed < p["minimum_observation_s"]:
                return
            early = elapsed < p["decision_delay_s"]
            if (
                early
                and self.early_checked is not None
                and t - self.early_checked < p["early_check_interval_s"] - 1e-8
            ):
                return
            ts = np.array([z[0] for z in self.history])
            xs = np.array([z[1] for z in self.history])
            result = classify_wearing(ts - self.trigger, xs, self.wearing_profile, elapsed)
            mode = "wearing"
            if early:
                self.early_checked = t
                candidate = result["prediction"] if result else None
                if candidate is None or candidate != self.early_candidate:
                    self.early_candidate = candidate
                    self.early_since = t if candidate else None
                    return
                if t - self.early_since < p["early_stability_s"] - 1e-8:
                    return

                if (
                    self.last_emission_device_s is not None
                    and t - self.last_emission_device_s < p["minimum_result_interval_s"]
                ):
                    return
            self.short_return = result["prediction"].endswith("_shrug")
            self.hold_release = None

            if "onset_s" in result:
                onset = self.trigger + result["onset_s"]
                b = (ts >= onset + PARAMETERS["reference_start_s"]) & (
                    ts < onset + PARAMETERS["reference_end_s"]
                )
                self.reference = np.median(xs[b, :, :3], axis=0)
                self.release_sensor = None
                self.held_angle = None
                if not self.short_return:
                    h = (ts >= onset + PARAMETERS["hold_start_s"]) & (
                        ts < onset + PARAMETERS["hold_end_s"]
                    )
                    held = angles(np.median(xs[h, :, :3], axis=0), self.reference)
                    js = (
                        [0, 1]
                        if result.get("side") == "both"
                        else [0]
                        if result.get("side") == "left"
                        else [1]
                        if result.get("side") == "right"
                        else [0, 1]
                    )
                    self.release_sensor = max(js, key=lambda j: held[j])
                    self.held_angle = float(held[self.release_sensor])
                    if result["prediction"].endswith("_hold"):
                        self.hold_release = HoldRelease(
                            self.reference, np.median(xs[h, :, :3], axis=0), js
                        )
                        # Include movement after the hold window but before the
                        # result, so a continued rise is not mistaken for rest.
                        for tt, xx in zip(
                            ts[h | (ts >= onset + PARAMETERS["hold_end_s"])],
                            xs[h | (ts >= onset + PARAMETERS["hold_end_s"])],
                        ):
                            self.hold_release.update(float(tt), xx[:, :3])
            self.total += 1
            self.last_emission_device_s = t
            self.last_result = {
                "event": "result",
                "index": self.total,
                "device_s": t,
                "trigger_device_s": self.trigger,
                "prediction": result["prediction"],
                "decision_mode": mode,
                "decision_latency_s": elapsed,
                "name": NAMES[result["prediction"]],
                "features": result,
            }
            self.callback(self.last_result)
            self.phase = "release"
            self.quiet_since = None
            self.release_started = t
            return
        if self.phase == "release":
            speed = np.max(np.linalg.norm(x[:, 3:] - self.bias, axis=1))
            current = angles(x[:, :3], self.reference)
            if self.short_return:
                returned = True
            elif self.hold_release is not None:
                returned = self.hold_release.update(t, x[:, :3])
            elif self.held_angle is not None and self.held_angle >= 2.0:
                j = self.release_sensor
                returned = (
                    current[j] <= max(1.5, min(3.0, 0.4 * self.held_angle))
                    and current[j] <= 0.6 * self.held_angle
                )
            else:
                returned = np.max(current) <= p["return_tolerance_deg"]
            quiet = returned and speed <= p["quiet_speed_dps"]
            self.quiet_since = (
                (self.quiet_since if self.quiet_since is not None else t)
                if quiet
                else None
            )
            settling = (
                p["short_rearm_seconds"]
                if self.short_return
                else p["hold_rearm_seconds"]
                if self.hold_release is not None
                else p["rearm_seconds"]
            )
            if self.quiet_since is not None and t - self.quiet_since >= settling:
                quiet_samples = np.array(
                    [z[1] for z in self.history if z[0] >= self.quiet_since]
                )
                self.rearm(t, quiet_samples)
            else:
                self.recover_unresolved(t)

    def snapshot(self):
        return {
            "state": self.phase,
            "reason": self.reason,
            "count": self.total,
            "last_result": self.last_result,
            "generation": self.generation,
            "device_s": self.last_t,
        }


class Pairer:
    def __init__(self, detector):
        self.detector = detector
        self.clear()

    def clear(self):
        self.last = {}
        self.raw = {a: deque(maxlen=7) for a in ["0x68", "0x69"]}
        self.left = deque(maxlen=16)
        self.right = deque(maxlen=16)

    def feed(self, row):
        try:
            address = row["address"]
            t = float(row["device_ms"]) / 1000
            seq = int(row["sequence"])
            x = np.array([float(row[k]) for k in KEYS])
            missing = int(row.get("missing_before", 0))
            if (
                address not in self.raw
                or not np.isfinite(t)
                or not np.isfinite(x).all()
            ):
                raise ValueError()
        except (ValueError, KeyError, TypeError):
            self.clear()
            self.detector.reset("invalid_row")
            return
        old = self.last.get(address)
        if missing or (
            old is not None
            and (((seq - old[1]) % 65536) != 1 or not 0 < t - old[0] <= 0.03)
        ):
            self.clear()
            self.detector.reset("data_gap")
        self.last[address] = (t, seq)
        if not self.raw[address]:
            self.raw[address].extend([x.copy() for _ in range(6)])
        self.raw[address].append(x)
        smoothed = np.mean(self.raw[address], axis=0)
        (self.left if address == "0x68" else self.right).append((t, smoothed))
        while (
            self.left and len(self.right) >= 2 and self.left[0][0] <= self.right[-1][0]
        ):
            lt, lx = self.left.popleft()
            if lt < self.right[0][0]:
                continue
            rt = np.array([v[0] for v in self.right])
            rx = np.array([v[1] for v in self.right])
            j = int(np.searchsorted(rt, lt))
            j = max(1, j)
            if rt[j] - rt[j - 1] > 0.03:
                self.detector.reset("pair_gap")
                continue
            aligned = np.array([np.interp(lt, rt, rx[:, k]) for k in range(6)])
            self.detector.push(lt, np.stack([lx, aligned]))


class Tail:
    def __init__(self, path):
        self.file = open(path)
        self.pending = ""
        self.fields = None

    def read(self):
        self.pending += self.file.read(262144)
        lines = self.pending.split("\n")
        self.pending = lines.pop()
        result = []
        for line in lines:
            values = next(csv.reader([line]))
            if self.fields is None:
                self.fields = values
            elif len(values) == len(self.fields):
                result.append(dict(zip(self.fields, values)))
            else:
                result.append({})
        return result


def run(args):
    running = True

    def stop(*_):
        nonlocal running
        running = False

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    events = open(args.events, "a", buffering=1)

    def log(e):
        if e.get("event") == "result":
            e["host_unix_s"] = time.time()
        events.write(
            json.dumps({"host_unix_s": time.time(), **e}, ensure_ascii=False) + "\n"
        )

    log(
        {
            "event": "start",
            "token": args.token,
            "csv": str(args.csv),
            "stream_parameters": STREAM_PARAMETERS,
        }
    )
    selected_profile = json.loads(args.wearing_profile.read_text())
    d = Detector(selected_profile, log)
    pairer = Pairer(d)
    tail = Tail(args.csv)
    log(
        {
            "event": "wearing_profile",
            "profile_id": selected_profile["id"],
            "calibration_kind": "motion",
        }
    )
    last_pair = time.monotonic()
    last_write = 0
    stale = False
    try:
        while running and (not args.parent_pid or os.getppid() == args.parent_pid):
            rows = tail.read()
            for row in rows:
                prior = d.last_t
                pairer.feed(row)
                if d.last_t is not None and d.last_t != prior:
                    last_pair = time.monotonic()
                    stale = False
            now = time.monotonic()
            if now - last_pair > 0.7 and not stale:
                d.reset("stream_stale")
                pairer.clear()
                stale = True
                log({"event": "stream_stale"})
            if now - last_write >= 0.1:
                state = d.snapshot()
                if stale:
                    state.update(state="waiting")
                state.update(
                    token=args.token,
                    host_unix_s=time.time(),
                    csv=str(args.csv),
                    wearing_profile_id=selected_profile["id"],
                    calibration_kind="motion",
                )
                tmp = args.status.with_suffix(".tmp")
                tmp.write_text(json.dumps(state, ensure_ascii=False))
                tmp.replace(args.status)
                last_write = now
            time.sleep(0.02)
    finally:
        log({"event": "stopped", "results": d.total})
        tail.file.close()
        events.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--csv", type=Path, required=True)
    parser.add_argument("--status", type=Path, required=True)
    parser.add_argument("--events", type=Path, required=True)
    parser.add_argument("--token", required=True)
    parser.add_argument("--parent-pid", type=int, default=0)
    parser.add_argument("--wearing-profile", type=Path, required=True)
    run(parser.parse_args())


if __name__ == "__main__":
    main()
