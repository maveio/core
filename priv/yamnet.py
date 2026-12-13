"""Classify mono 16 kHz signed 16-bit PCM in overlapping YAMNet windows."""
import json
import sys

import numpy as np
from ai_edge_litert.interpreter import Interpreter

# AudioSet indices for the pinned model. Keep only the strongest matching
# sound per window so related classes cannot produce competing captions.
CLASSES = {
    11: "scream", 13: "laughter", 19: "crying", 20: "baby", 61: "cheering",
    62: "applause", 70: "bark", 132: "music", 281: "thunder", 302: "horn",
    349: "doorbell", 353: "knock", 384: "phone", 389: "alarm", 390: "siren",
}
HOP = 7680
RATE = 16000


def windows(model, source):
    inp = model.get_input_details()[0]
    out = model.get_output_details()[0]
    size = int(inp["shape"][-1])
    indices = list(CLASSES)
    data = source.read(size * 2)
    while data:
        samples = np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768
        model.set_tensor(inp["index"], np.pad(samples, (0, size - len(samples))))
        model.invoke()
        scores = model.get_tensor(out["index"])[0]
        index = indices[np.argmax(scores[indices])]
        yield CLASSES[index] if scores[index] >= 0.5 else None
        data = data[HOP * 2:] + source.read(HOP * 2)


def onset(start):
    # Use the midpoint between adjacent window centers at a label change.
    return (start + 0.5) * HOP / RATE if start else 0.0


def events(model, source):
    current = None
    start = 0
    count = 0
    for count, label in enumerate(windows(model, source), 1):
        if label != current:
            if current and count - 1 - start >= 2:
                yield [current, onset(start), min((count - 0.5) * HOP / RATE, source.tell() / (2 * RATE))]
            current = label
            start = count - 1
    if current and count - start >= 2:
        yield [current, onset(start), source.tell() / (2 * RATE)]


if __name__ == "__main__":
    model_path, pcm_path, output_path = sys.argv[1:]
    interpreter = Interpreter(model_path=model_path, num_threads=1)
    interpreter.allocate_tensors()
    with open(pcm_path, "rb") as audio, open(output_path, "w") as output:
        json.dump(list(events(interpreter, audio)), output)
