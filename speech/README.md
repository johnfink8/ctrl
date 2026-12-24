# Voice files

Loaded by `Sources/CtrlTTS` and copied into the app by `scripts/build-app.sh`. All are Apache-2.0 (see `LICENSE`).

| Folder | What it is | Source |
|---|---|---|
| `paradee-8m-coreml/v1.3/int8` | Paradee-8M v1.3 speech model, int8 | [FluidInference/paradee-8m-coreml](https://huggingface.co/FluidInference/paradee-8m-coreml), converted from [Paradee-8M](https://huggingface.co/sahilmahendrakar/Paradee-8M-v1.3) |
| `paradee-8m-coreml/v1.3/g2p` | Paradee's word list and model for unknown words | same |
| `misaki` | American English pronunciation dictionaries | [Misaki](https://github.com/hexgrad/misaki), via [MisakiSwift](https://github.com/mlalma/MisakiSwift) |

The `paradee-8m-coreml/v1.3` path is the layout FluidAudio looks for.
