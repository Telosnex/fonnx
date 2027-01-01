## Source
The files are on Hugging Face in
[`telosnex/fonnx`](https://huggingface.co/telosnex/fonnx), not in Git.
`dart run tool/fetch_hf_models.dart dartPrompt` downloads them here, and
`ensureFonnxRuntimeModel` downloads them in an app.

They are DART-Prompt-308M by Harvard-LocalLegends,
[`Harvard-LocalLegends/DART-Prompt-308M`](https://huggingface.co/Harvard-LocalLegends/DART-Prompt-308M)
at revision `9567424164877da2913039fbaa9d3d2565ea0abe`, under the MIT license
(`lib/models/dartPrompt/LICENSE-MIT`):

| fonnx file | Source file | SHA-256 |
|---|---|---|
| `dart_prompt_308m_int8_weights.onnx` | `onnx/model_quantized.onnx` (`e08842c6…474e`), converted | `f1f5c11b…d84b` |
| `dart_prompt_308m_tokenizer.bin` | `tokenizer.json` (`54227b6a…ae2e`), converted | `0b4bc5fe…a863` |

`tool/dart_prompt/convert_model.py` makes the model file, and
`tool/wolf_defender/convert_tokenizer.dart` makes the tokenizer file.

## Conversion
The source file uses `MatMulInteger`. The fonnx file has the same int8
weights in `MatMulNBits`. Decisions at 0.5 that changed from the result of
the same file on an Apple M4 Max, ORT 1.31.1, on texts of one window. The
runs of the source file stopped early, so the counts differ:

| | Source file | fonnx file |
|---|---|---|
| WebAssembly (Node) | 11 of 170 | 1 of 217 |
| x86-64 (Docker emulation, no AVX2 or VNNI) | 7 of 66 | 1 of 217 |

The one change of the fonnx file is the same text on both, 0.487 to 0.512. The
largest difference in its probabilities was 0.057, and 0.111 on the goldens.

On 3,783 labeled texts on the M4 Max, 32 decisions differ between the two
files. The fonnx file missed 13.5% of the injections and flagged 4.3% of the
clean texts; the source file, 13.7% and 4.5%.

## Runtime
The tokenizer and windows are those of Wolf Defender, with the normalizer of
DART-Prompt first (`lib/models/dartPrompt/src/dart_prompt_normalizer.dart`).
The result of a long text is the highest probability of its windows.

## Goldens
`test/data/dart_prompt/golden.json` is from
`tool/dart_prompt/make_goldens.py`.
