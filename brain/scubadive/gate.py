"""On-device voice gate: Silero VAD, then a CAM++ speaker check against the enrolled owner.

Nothing that fails the gate leaves this process.
"""

import wave
from dataclasses import dataclass
from pathlib import Path

import numpy as np
import onnxruntime as ort

MODELS = Path(__file__).resolve().parents[2] / "models"
VOICEPRINT = Path.home() / ".scubadive" / "voiceprint.npy"
RATE = 16000
CHUNK = 512
SPEECH_PROB = 0.5
OPEN_CHUNKS = 3
HANGOVER_CHUNKS = 16
PREROLL_CHUNKS = 10
MIN_SPEECH_S = 0.6
ACCEPT_SCORE = 0.5


def read_wav(path: Path) -> np.ndarray:
    with wave.open(str(path)) as w:
        raw = w.readframes(w.getnframes())
        audio = np.frombuffer(raw, dtype=np.int16).astype(np.float32) / 32768
        audio = audio.reshape(-1, w.getnchannels()).mean(axis=1)
        rate = w.getframerate()
    if rate != RATE:
        audio = np.interp(np.arange(0, len(audio), rate / RATE), np.arange(len(audio)), audio).astype(np.float32)
    return audio


class Vad:
    """Silero VAD v5/v6 on 512-sample chunks at 16 kHz."""

    def __init__(self):
        self.session = ort.InferenceSession(str(MODELS / "silero_vad.onnx"), providers=["CPUExecutionProvider"])
        self.reset()

    def reset(self):
        self.state = np.zeros((2, 1, 128), dtype=np.float32)
        self.context = np.zeros(64, dtype=np.float32)

    def prob(self, chunk: np.ndarray) -> float:
        x = np.concatenate([self.context, chunk])[None].astype(np.float32)
        out, self.state = self.session.run(None, {"input": x, "state": self.state, "sr": np.array(RATE, dtype=np.int64)})
        self.context = chunk[-64:]
        return float(out[0, 0])


def kaldi_fbank(audio: np.ndarray, bins: int = 80) -> np.ndarray:
    """Kaldi-style log mel filterbank (25 ms window, 10 ms shift, povey window), as WeSpeaker trains on."""
    audio = audio * 32768
    size, shift, nfft = 400, 160, 512
    count = 1 + (len(audio) - size) // shift
    frames = np.lib.stride_tricks.sliding_window_view(audio, size)[::shift][:count].astype(np.float64)
    frames = frames - frames.mean(axis=1, keepdims=True)
    frames = np.concatenate([frames[:, :1] - 0.97 * frames[:, :1], frames[:, 1:] - 0.97 * frames[:, :-1]], axis=1)
    frames *= np.power(0.5 - 0.5 * np.cos(2 * np.pi * np.arange(size) / (size - 1)), 0.85)
    power = np.abs(np.fft.rfft(frames, nfft)) ** 2
    mel = lambda f: 1127 * np.log(1 + f / 700)
    edges = np.linspace(mel(20), mel(RATE / 2), bins + 2)
    freqs = mel(np.arange(nfft // 2 + 1) * RATE / nfft)
    left, centre, right = edges[:-2, None], edges[1:-1, None], edges[2:, None]
    banks = np.maximum(0, np.minimum((freqs - left) / (centre - left), (right - freqs) / (right - centre)))
    feats = np.log(np.maximum(power @ banks.T, np.finfo(np.float32).eps))
    return (feats - feats.mean(axis=0)).astype(np.float32)


class Speaker:
    """CAM++ (WeSpeaker, VoxCeleb, large-margin fine-tuned) speaker embeddings."""

    def __init__(self):
        self.session = ort.InferenceSession(str(MODELS / "campplus_voxceleb.onnx"), providers=["CPUExecutionProvider"])
        self.input = self.session.get_inputs()[0].name

    def embed(self, audio: np.ndarray) -> np.ndarray:
        vector = self.session.run(None, {self.input: kaldi_fbank(audio)[None]})[0][0]
        return vector / np.linalg.norm(vector)


@dataclass
class Verdict:
    accepted: bool
    score: float
    audio: np.ndarray


class Gate:
    """Feeds mic chunks; returns a Verdict when a speech segment ends."""

    def __init__(self, voiceprint: np.ndarray | None = None):
        self.vad = Vad()
        self.speaker = Speaker()
        self.voiceprint = voiceprint if voiceprint is not None else load_voiceprint()
        self.pending = np.zeros(0, dtype=np.float32)
        self.preroll: list[np.ndarray] = []
        self.segment: list[np.ndarray] = []
        self.speech_run = 0
        self.silence_run = 0

    def feed(self, samples: np.ndarray) -> list[Verdict]:
        self.pending = np.concatenate([self.pending, samples.astype(np.float32)])
        verdicts = []
        while len(self.pending) >= CHUNK:
            chunk, self.pending = self.pending[:CHUNK], self.pending[CHUNK:]
            verdict = self.step(chunk)
            if verdict is not None:
                verdicts.append(verdict)
        return verdicts

    def step(self, chunk: np.ndarray) -> Verdict | None:
        speech = self.vad.prob(chunk) >= SPEECH_PROB
        if not self.segment:
            self.preroll = (self.preroll + [chunk])[-PREROLL_CHUNKS:]
            self.speech_run = self.speech_run + 1 if speech else 0
            if self.speech_run >= OPEN_CHUNKS:
                self.segment, self.preroll, self.silence_run = self.preroll, [], 0
            return None
        self.segment.append(chunk)
        self.silence_run = 0 if speech else self.silence_run + 1
        return self.close() if self.silence_run >= HANGOVER_CHUNKS else None

    def close(self) -> Verdict | None:
        audio = np.concatenate(self.segment)
        self.segment, self.speech_run = [], 0
        if len(audio) < MIN_SPEECH_S * RATE:
            return None
        return self.judge(audio)

    def judge(self, audio: np.ndarray) -> Verdict:
        if self.voiceprint is None:
            return Verdict(False, 0.0, audio)
        score = float(self.speaker.embed(audio) @ self.voiceprint)
        return Verdict(score >= ACCEPT_SCORE, score, audio)


def load_voiceprint() -> np.ndarray | None:
    return np.load(VOICEPRINT) if VOICEPRINT.exists() else None


def enroll(audio: np.ndarray, speaker: Speaker | None = None) -> np.ndarray:
    """Averages embeddings of 3 s windows of the owner's speech and saves the voiceprint."""
    speaker = speaker or Speaker()
    window = 3 * RATE
    pieces = [audio[i : i + window] for i in range(0, max(1, len(audio) - window + 1), window // 2)]
    print_ = np.mean([speaker.embed(p) for p in pieces if len(p) >= RATE], axis=0)
    print_ /= np.linalg.norm(print_)
    VOICEPRINT.parent.mkdir(parents=True, exist_ok=True)
    np.save(VOICEPRINT, print_)
    return print_


def run_clip(path: Path, voiceprint: np.ndarray | None = None) -> list[Verdict]:
    """Streams a recorded clip through the gate as the mic would, in 20 ms pieces."""
    gate = Gate(voiceprint)
    audio = read_wav(path)
    verdicts = []
    for start in range(0, len(audio), 320):
        verdicts += gate.feed(audio[start : start + 320])
    verdicts += gate.feed(np.zeros(HANGOVER_CHUNKS * CHUNK, dtype=np.float32))
    return verdicts
