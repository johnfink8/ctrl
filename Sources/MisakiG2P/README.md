# MisakiG2P

English text to phonemes, copied from [MisakiSwift](https://github.com/mlalma/MisakiSwift) at commit
b7477b1, a Swift port of [Misaki](https://github.com/hexgrad/misaki). Both are Apache-2.0 (see `LICENSE`).

Changes from MisakiSwift:

- The MLX network for unknown words is replaced by a `guess` closure, and `MToken` is a local type, so there are no
  package dependencies.
- Dictionaries load from a folder the caller names, and a missing or unreadable one throws.
- `pronounceInContext` lets the caller choose a word's pronunciation from the words around it.
- Text such as "2.5s" is no longer spelled out as if it were initials, which dropped its digits.
- Fixed a crash on numbers such as "105" inside a longer word, and the wording of numbers from one million up.
- Numbers with decimals no longer pass through `Double`, which made some, such as "1,234.56", another number, and
  ones too big for an `Int` are read digit by digit instead of crashing.
