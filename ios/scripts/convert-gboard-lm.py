#!/usr/bin/env python3
"""Convert Gboard's English next-word LSTM into Jex's `jex-lm.bin` (read by ContextLanguageModel).

  uvx --from tflite --with numpy --with marisa-trie python -I scripts/convert-gboard-lm.py PACK OUT

PACK is a Gboard language pack's main dictionary, xz-decompressed (the "en-US" / "en-840" pack
Gboard downloads; the URL and md5 are in the signed Android APK's dictionary manifest). Bring your
own pack: neither the pack nor the converted `jex-lm.bin` is distributed in this repository.
`ios/.gitignore` keeps `ios/NeuralLM/*.bin` out of Git, and `ios/project.yml` bundles
`ios/NeuralLM/jex-lm.bin` optionally when present.

What the pack holds, as found on 2026-12-05 (pack en-840 d3 2026081309):
- the LM's vocabulary as a marisa trie, after the path ".../lm.syms", then a uint16 table that
  maps model ids to the trie's key ids (model id -> trie id) 22 bytes past the trie's end;
- a TFLite model: embedding (V x 96, int8), one coupled-input-forget-gate LSTM cell
  ([x; h] -> 3 x 670 gates, int8, with bias; forget bias +1), a projection (96 x 670, int8),
  and the output layer (V x 96, int8, with bias) into a log-softmax. Its activations are two of
  Gboard's own ops, ScaleInvariantSigmoid(x) = max(x, 0) / max(1e-8, max(x)) and
  ScaleInvariantTanh(x) = x / max(1e-8, max|x|), each over the whole gate vector (read from
  the op's arm64 code in Gboard's native library).

`jex-lm.bin`, little endian: "JXLM", u32 version 1, u32 V, embed, cell, gates, bos, unk, pad,
f32 forget bias, f32 scales of E, Wg, Wp, Wo; then E int8[V*embed], Wg int8[gates*(2*embed)],
bg f32[gates], Wp int8[embed*cell], Wo int8[V*embed], bo f32[V], and V NUL-terminated UTF-8 words
in model-id order. --check also prints a few predictions to compare with the reference.
"""
import argparse, struct, sys
import numpy as np
import marisa_trie
import tflite

ap = argparse.ArgumentParser()
ap.add_argument('pack'); ap.add_argument('out'); ap.add_argument('--check', action='store_true')
a = ap.parse_args()
d = open(a.pack, 'rb').read()

# Vocabulary: the marisa trie after the lm.syms path, then the model-id table.
path = d.find(b'/lm.syms')
assert path > 0, 'no lm.syms in this pack'
start = d.find(b'We love Marisa.', path)
trie = marisa_trie.BinaryTrie(); trie.frombytes(d[start:start + 4_000_000])
V = len(trie); end = start + len(trie.tobytes())
perm = None
for skip in range(0, 64, 2):
    cand = np.frombuffer(d[end + skip:end + skip + 2 * V], dtype='<u2').astype(np.int64)
    if len(cand) == V and cand.max() == V - 1 and len(np.unique(cand)) == V:
        perm = cand; break
assert perm is not None, 'no model-id table after the trie'
key_of = {i: k for k, i in trie.items()}
words = [key_of[int(perm[m])] for m in range(V)]
model_id = {w: m for m, w in enumerate(words)}

# The LSTM: the TFLite model whose output has V entries and uses ScaleInvariantSigmoid.
OPS = {v: k for k, v in tflite.BuiltinOperator.__dict__.items() if not k.startswith('_')}
found = None
i = d.find(b'TFL3')
while i >= 0 and found is None:
    buf = d[i - 4:]
    try:
        m = tflite.Model.GetRootAsModel(buf, 0); sg = m.Subgraphs(0)
        out = sg.Tensors(sg.Outputs(0))
        customs = {m.OperatorCodes(k).CustomCode() for k in range(m.OperatorCodesLength())}
        if out.ShapeLength() and out.ShapeAsNumpy()[-1] == V and b'ScaleInvariantSigmoid' in customs:
            found = (m, sg, buf)
    except Exception:
        pass
    i = d.find(b'TFL3', i + 1)
assert found, 'no LSTM model with that vocabulary'
m, sg, buf = found

def tensor(idx, dequant=False):
    x = sg.Tensors(idx); raw = m.Buffers(x.Buffer()).DataAsNumpy().tobytes()
    dt = {tflite.TensorType.INT8: np.int8, tflite.TensorType.FLOAT32: np.float32,
          tflite.TensorType.INT64: np.int64, tflite.TensorType.INT32: np.int32}[x.Type()]
    arr = np.frombuffer(raw, dtype=dt).reshape(x.ShapeAsNumpy() if x.ShapeLength() else ())
    scale = float(x.Quantization().ScaleAsNumpy()[0]) if dt == np.int8 else 1.0
    return arr, scale

ops = []
for k in range(sg.OperatorsLength()):
    op = sg.Operators(k); oc = m.OperatorCodes(op.OpcodeIndex())
    ops.append((OPS.get(max(oc.BuiltinCode(), oc.DeprecatedBuiltinCode())), list(op.InputsAsNumpy())))
gather = next(ins for name, ins in ops if name == 'GATHER')
fcs = [ins for name, ins in ops if name == 'FULLY_CONNECTED']
adds = [ins for name, ins in ops if name == 'ADD']
nes = [ins for name, ins in ops if name == 'NOT_EQUAL']
E, sE = tensor(gather[0]); Wg, sWg = tensor(fcs[0][1]); bg, _ = tensor(fcs[0][2])
Wp, sWp = tensor(fcs[1][1]); Wo, sWo = tensor(fcs[2][1]); bo, _ = tensor(fcs[2][2])
fbias = float(next(tensor(c)[0] for ins in adds for c in ins if sg.Tensors(c).ShapeLength() == 0 or len(sg.Tensors(c).ShapeAsNumpy()) == 0))
pad = int(tensor(nes[0][1])[0])
embed, cell, gates = E.shape[1], Wp.shape[1], Wg.shape[0]
assert E.shape == (V, embed) and Wg.shape == (gates, 2 * embed) and gates == 3 * cell and Wo.shape == (V, embed)
bos, unk = model_id[b'<S>'], model_id[b'<UNK>']

with open(a.out, 'wb') as f:
    f.write(b'JXLM' + struct.pack('<8I', 1, V, embed, cell, gates, bos, unk, pad))
    f.write(struct.pack('<5f', fbias, sE, sWg, sWp, sWo))
    for arr in (E.astype(np.int8), Wg.astype(np.int8), bg.astype('<f4'), Wp.astype(np.int8), Wo.astype(np.int8), bo.astype('<f4')):
        f.write(arr.tobytes())
    f.write(b''.join(w + b'\0' for w in words))
print(f'{a.out}: V={V} embed={embed} cell={cell} bos={bos} unk={unk} pad={pad} forget+{fbias}', file=sys.stderr)

if a.check:
    Ef, Wgf, Wpf, Wof = E * sE, Wg * sWg, Wp * sWp, Wo * sWo
    ssig = lambda x: np.maximum(x, 0) / max(1e-8, float(x.max()))
    stanh = lambda x: x / max(1e-8, float(np.abs(x).max()))
    for phrase in ['thank', 'see you', 'let me', 'I want to go', 'can you']:
        h = np.zeros(embed, np.float32); c = np.zeros(cell, np.float32)
        for w in [b'<S>'] + phrase.encode().split():
            g = Wgf @ np.concatenate([Ef[model_id[w]], h]) + bg
            z, fg, o = g[:cell], ssig(g[cell:2 * cell] + fbias), g[2 * cell:]
            c = fg * c + (1 - fg) * stanh(z); h = Wpf @ (ssig(o) * stanh(c))
        lg = Wof @ h + bo
        print(phrase, '->', [words[k].decode() for k in np.argsort(-lg)[:6]], file=sys.stderr)
