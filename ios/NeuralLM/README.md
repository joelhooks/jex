# NeuralLM

`jex-lm.bin` is an optional neural context language model bundled at build time and never committed
to this repository (`.gitignore` excludes `*.bin`).

`ios/project.yml` marks `NeuralLM/jex-lm.bin` as an optional resource for both `HEXMobile` and
`HEXKeyboard`. Without it, Jex builds and runs normally using Hex's built-in typing model alone.

To generate `jex-lm.bin` yourself from a signed Gboard Android APK's English (`en-840`) language
pack, follow the step-by-step instructions in the root [`README.md`](../../README.md#3-optional-neural-language-model-jex-lmbin)
and [`ios/scripts/convert-gboard-lm.py`](../scripts/convert-gboard-lm.py).
