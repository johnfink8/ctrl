# Third-party notices

ctrl itself is under the Apache License 2.0, in [LICENSE](LICENSE). Works marked Apache-2.0 below are under that same licence text.

## In this repository

| Work | Where | Licence |
|---|---|---|
| [Paradee-8M v1.3](https://huggingface.co/sahilmahendrakar/Paradee-8M-v1.3), as [converted to Core ML by FluidInference](https://huggingface.co/FluidInference/paradee-8m-coreml) | `speech/paradee-8m-coreml` | Apache-2.0 |
| [Misaki](https://github.com/hexgrad/misaki) pronunciation dictionaries | `speech/misaki` | Apache-2.0 |
| [MisakiSwift](https://github.com/mlalma/MisakiSwift), a Swift port of Misaki, changed as its [README](Sources/MisakiG2P/README.md) says | `Sources/MisakiG2P` | Apache-2.0 |

## Built into Ctrl Core

SwiftPM fetches [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0) when ctrl is built. FluidAudio brings
[text-processing-rs](https://github.com/FluidInference/text-processing-rs) (Apache-2.0) as a finished library, with these inside:

| Work | Licence |
|---|---|
| [NVIDIA NeMo Text Processing](https://github.com/NVIDIA/NeMo-text-processing) grammars, Copyright (c) NVIDIA CORPORATION & AFFILIATES | Apache-2.0 |
| [rustfst](https://github.com/Garvys/rustfst), Copyright (c) Alexandre Caulier and the rustfst contributors | MIT or Apache-2.0, used under Apache-2.0 |
| [flate2](https://github.com/rust-lang/flate2-rs), Copyright (c) Alex Crichton and the flate2 contributors | MIT or Apache-2.0, used under Apache-2.0 |
| [superslice](https://github.com/alkis/superslice-rs) | Apache-2.0 |
| The [Rust](https://github.com/rust-lang/rust) standard library, and the crates adler2, anyhow, bimap, bitflags, cfg-if, crc32fast, either, getrandom, itertools, lazy_static, libc, minimal-lexical, miniz_oxide, num-traits, once_cell, ppv-lite86, rand, rand_chacha, rand_core, serde, typenum and zerocopy | MIT or Apache-2.0, used under Apache-2.0 |
| [nom](https://github.com/rust-bakery/nom), [ordered-float](https://github.com/reem/rust-ordered-float), [simd-adler32](https://github.com/mcountryman/simd-adler32), [generic-array](https://github.com/fizyk20/generic-array) and [memchr](https://github.com/BurntSushi/memchr) | MIT, texts below |

FluidAudio also has data for a voice called LuxTTS, which is derived from espeak-ng and under the GPL. ctrl doesn't use that voice.
SwiftPM leaves the data in the build folder as `FluidAudio_LuxTtsG2pResources.bundle`, and `scripts/build-app.sh` doesn't copy it into the
apps. Leave it out of anything you distribute, unless you mean to meet the terms of the GPL.

### text-processing-rs NOTICE

```text
text-processing-rs
Copyright 2026 FluidInference

This product is a Rust port of NVIDIA NeMo Text Processing
(https://github.com/NVIDIA/NeMo-text-processing), which is licensed
under the Apache License, Version 2.0.

   Copyright (c) NVIDIA CORPORATION & AFFILIATES.
   Licensed under the Apache License, Version 2.0.

In addition, when built with the optional `fst-engine` feature, this
product includes and redistributes artifacts derived from NVIDIA NeMo
Text Processing (Apache-2.0, pinned commit
1f1263579fe57ba7ed783cad3dddee710fcc5064):

   * the compiled weighted-FST grammars under `grammars/` (exported from
     NeMo's Pynini source), and
   * the text-normalization test fixtures under `tests/fixtures/`
     (copied from, or regenerated as the deterministic output of, NeMo's
     `data_text_normalization` test cases).

This product's binary distributions (e.g. the published xcframework) also
statically link third-party libraries. See THIRD-PARTY-LICENSES.md for the
full list and their licenses.
```

### nom

```text
Copyright (c) 2014-2019 Geoffroy Couprie

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE
LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
```

### ordered-float

```text
Copyright (c) 2015 Jonathan Reem

Permission is hereby granted, free of charge, to any
person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the
Software without restriction, including without
limitation the rights to use, copy, modify, merge,
publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software
is furnished to do so, subject to the following
conditions:

The above copyright notice and this permission notice
shall be included in all copies or substantial portions
of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF
ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED
TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION
OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR
IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.
```

### simd-adler32

```text
MIT License

Copyright (c) [2021] [Marvin Countryman]

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### generic-array

```text
The MIT License (MIT)

Copyright (c) 2015 Bartłomiej Kamiński

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### memchr

```text
The MIT License (MIT)

Copyright (c) 2015 Andrew Gallant

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```
