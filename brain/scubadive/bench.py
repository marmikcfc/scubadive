"""Measures Dexter's warm step latency and pointer error on the upstream parity fixtures."""

import io
import json
import statistics
import time
from pathlib import Path

import numpy as np
from PIL import Image

from dexter_server.runner import Fire
from scubadive.dexter import load_runner

FIXTURES = Path(__file__).resolve().parents[1] / "fixtures"


def load_fire(index: int) -> Fire:
    raw = np.load(FIXTURES / f"fire_{index}.npz", allow_pickle=True)
    return Fire(
        list(raw["JPEGS"][0]),
        raw["STATES"][0].tolist(),
        raw["OBS_TIMES"][0].tolist(),
        float(raw["INSTRUCTION_START"][0, 0]),
        raw["TASK"][0, 0].decode(),
    )


def main(repeats: int = 10) -> dict:
    started = time.perf_counter()
    runner = load_runner()
    load_s = time.perf_counter() - started
    expected = json.loads((FIXTURES / "results_mlx.json").read_text())
    rows = []
    for index, want in enumerate(expected):
        fire = load_fire(index)
        width, height = Image.open(io.BytesIO(fire.jpegs[-1])).size
        runner.run(fire)
        times = []
        for _ in range(repeats):
            t = time.perf_counter()
            got = runner.run(fire)
            times.append((time.perf_counter() - t) * 1000)
        gap = np.abs(np.subtract(got.pointer_xy, want["pointer_xy"])) * (width, height)
        rows.append({
            "instruction": want["instruction"],
            "pointer_px": [round(got.pointer_xy[0] * width, 1), round(got.pointer_xy[1] * height, 1)],
            "error_px": round(float(gap.max()), 2),
            "status_match": int(np.argmax(got.task_status)) == int(np.argmax(want["task_status"])),
            "step_ms_median": round(statistics.median(times), 1),
            "step_ms_p90": round(sorted(times)[int(0.9 * (len(times) - 1))], 1),
        })
    report = {"load_s": round(load_s, 1), "frame": f"{width}x{height}", "fixtures": rows}
    print(json.dumps(report, indent=1))
    return report
