"""Dexter-1 0.8B on MLX, loaded from the OsaurusAI MXFP8 bundle."""

import io
from pathlib import Path

import mlx.core as mx
import mlx.nn as nn
import numpy as np
from mlx.utils import tree_unflatten
from PIL import Image

import dexter_server.mlx_runner as mlx_runner
from dexter_mlx.backbone import MlxBackbone, PrefixOutputs, convert_tensor, gather_slots, map_checkpoint_key
from dexter_mlx.config import TORCH_HEAD_PREFIXES
from dexter_model.episode import ActionDim, TaskStatus, format_task_prompt
from dexter_server.config import CAPTURE_SIZES, COMPLETE_THRESHOLD, IMPOSSIBLE_THRESHOLD, PLAY_NUMBERS, PROMPT_DEVICE
from dexter_server.runner import Fire

MODEL_DIR = Path(__file__).resolve().parents[2] / "models" / "Dexter-1-0.8B-MXFP8"
PORT = 8765
MAX_CALLS = 4
SETTLED = 0.005  # of the screen, about 6 px at 1280 wide
STATUS_NAMES = {None: "in_progress", TaskStatus.COMPLETE: "complete", TaskStatus.IMPOSSIBLE: "impossible"}


def is_mxfp8_module(path: str, module) -> bool:
    if path == "embed_tokens":
        return isinstance(module, nn.Embedding)
    if not isinstance(module, nn.Linear) or path in ("state_proj", "visual.patch_embed"):
        return False
    return path.startswith(("language.layers.", "visual.blocks.", "visual.merger."))


class Mxfp8Backbone(MlxBackbone):
    """The stock backbone, but its compute dtype comes from an unquantized tensor."""

    def encode_prefix(self, inputs):
        dtype = self.head_tokens.weight.dtype
        sources = {
            inputs.segments["TEXT"]: self.embed_tokens(mx.array(inputs.token_ids)),
            inputs.segments["STATE"]: self.state_proj(mx.array(inputs.projection_state).astype(dtype)),
        }
        if inputs.fovea is not None:
            sources[inputs.segments["FOVEA"]] = self.encode_image(inputs.fovea)[None]
        sources[inputs.segments["HEAD"]] = self.head_tokens.weight[None]
        sources[inputs.segments["FRAME"]] = self.encode_image(inputs.frame)[None]
        embeds = gather_slots(inputs, sources)
        hidden = self.language(embeds, inputs.positions)
        mx.eval(embeds, hidden)
        return PrefixOutputs(np.asarray(embeds.astype(mx.float32)), np.asarray(hidden.astype(mx.float32)))

    def encode_image(self, image):
        dtype = self.head_tokens.weight.dtype
        return self.visual(mx.array(image.patches).astype(dtype), image.height, image.width)


def load_mxfp8_weights(model: MlxBackbone, weights_file: Path, dtype: mx.Dtype) -> None:
    nn.quantize(model, group_size=32, bits=8, mode="mxfp8", class_predicate=is_mxfp8_module)
    loaded = {}
    for key, value in mx.load(str(weights_file)).items():
        if key.startswith(TORCH_HEAD_PREFIXES):
            continue
        scales = key.endswith(".scales")
        mapped = map_checkpoint_key(key[:-7] + ".weight" if scales else key)
        if mapped is None:
            continue
        if scales:
            loaded[mapped[:-7] + ".scales"] = value
        elif value.dtype == mx.uint32:
            loaded[mapped] = value
        else:
            loaded[mapped] = convert_tensor(mapped, value, dtype)
    model.update(tree_unflatten(list(loaded.items())))
    mx.eval(model.parameters())


def load_runner(model_dir: Path = MODEL_DIR) -> mlx_runner.MlxRunner:
    mlx_runner.MlxBackbone = Mxfp8Backbone
    mlx_runner.load_backbone_weights = load_mxfp8_weights
    return mlx_runner.MlxRunner.load(model_dir, mx.bfloat16, CAPTURE_SIZES)


def point(runner: mlx_runner.MlxRunner, instruction: str, jpeg: bytes, cursor: tuple[float, float]) -> dict:
    """Where `instruction` points on a still screen, and whether Dexter would click there or finds no target.

    Dexter steers the cursor a step at a time, so the cursor is fed back until it settles.
    `cursor` and the answer are fractions of the screen, so any capture size maps back exactly.
    """
    frame = Image.open(io.BytesIO(jpeg)).convert("RGB")
    size = min(CAPTURE_SIZES, key=lambda s: abs(s.width / s.height - frame.width / frame.height))
    out = io.BytesIO()
    frame.resize((size.width, size.height)).save(out, "JPEG", quality=90)
    still = out.getvalue()
    task = format_task_prompt(instruction, PROMPT_DEVICE, size.width, size.height)
    history = runner.checkpoint.n_history_cursor_states
    times = [i / runner.checkpoint.control_hz for i in range(history)]
    x, y = cursor
    for calls in range(1, MAX_CALLS + 1):
        states = [[x, y, 0.0, 0.0, 0.0]] * history
        result = runner.run(Fire([still, still], states, times, 0.0, task))
        moved = max(abs(result.pointer_xy[0] - x), abs(result.pointer_xy[1] - y))
        x, y = result.pointer_xy
        status = TaskStatus.crossed(result.task_status, COMPLETE_THRESHOLD, IMPOSSIBLE_THRESHOLD)
        if moved < SETTLED or status is not None:
            break
    click = bool((result.actions[:, ActionDim.CLICK_LEFT] > PLAY_NUMBERS.button_threshold).any())
    return {"x": x, "y": y, "status": STATUS_NAMES[status], "click": click, "calls": calls}
