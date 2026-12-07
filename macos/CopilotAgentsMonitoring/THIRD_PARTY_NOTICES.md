# Third-party notices

## models.dev catalog data

Agentic Watcher can download model price data from the public models.dev catalog (`https://models.dev/api.json`) when the user presses **Refresh** on the Tokens tab's "Fallback model prices" card. Accepted rates are stored locally in `~/Library/Application Support/CopilotAgentsMonitoring/model-pricing.json` (which repeats the attribution below). No models.dev data is bundled with the app or this repository; this notice file is copied into the app bundle (`Contents/Resources/THIRD_PARTY_NOTICES.md`) by `scripts/install-app.sh`.

Source: https://github.com/anomalyco/models.dev (license: https://github.com/anomalyco/models.dev/blob/dev/LICENSE)

```
MIT License

Copyright (c) 2025 models.dev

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

The catalog is community-maintained. It is not official GitHub Copilot or model-vendor pricing; the app uses it only for clearly labelled fallback estimates.

## Petdex (interoperability data only)

The optional pet feature reads Petdex-compatible pet packages and, only on explicit user action, Petdex's public manifest and one approved pet ZIP. No Petdex source code, artwork, manifest data or pet package is bundled with the app or this repository. The following interoperability facts were taken from the public Petdex project and re-implemented independently in Swift (`Sources/CAMCore/Pets/`): the sprite atlas geometry (192×208 cells, 8 columns, 9 or 11 rows; `src/lib/sprite-atlas.ts`), the nine animation rows with their frame counts and loop durations (`src/lib/pet-states.ts`), and the legacy/compact manifest field layout (`src/lib/public-manifest.ts`).

Source: https://github.com/crafter-station/petdex (license file: `LICENSE`)

```
MIT License

Copyright (c) 2026 Crafter Station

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

The MIT license covers Petdex's code. It does not license individual pets' artwork: pet licenses are unknown to this app, which shows them as unknown and stores pets only privately after the user confirms local use.

## llama.cpp runtime (integrated pet-expression engine)

Release builds embed the arm64 slice of the prebuilt llama.cpp Apple framework from release tag `b12589` (`llama-b12589-xcframework.zip`, SHA-256 `598ce106b5cd47af88f7acb3575fea066e4c6516f798db03abcdb11af5a88526`, pinned in `ThirdParty/llama-runtime.pin`) as `Contents/Frameworks/llama.framework`, re-signed ad hoc, without its headers. It is used only by the optional integrated Qwen pet-expression engine, loaded at run time from that exact path, and never linked into the app. No llama.cpp source code or binary is stored in this repository; `Sources/CLlamaBridge/llama_b12589_abi.h` reproduces only the subset of declarations from the tag's `include/llama.h` needed to call it.

Source: https://github.com/ggml-org/llama.cpp (tag `b12589`, license file: `LICENSE`)

```
MIT License

Copyright (c) 2023-2026 The ggml authors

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

The upstream framework statically combines llama.cpp, ggml and llama.cpp's vendored components (see the tag's `vendor/` and `licenses/` folders, for example nlohmann/json under the MIT license in `licenses/LICENSE-jsonhpp`, and the public-domain/MIT-licensed stb, miniaudio and hashing sources). Those components remain under their own upstream terms.

## Qwen2.5-1.5B-Instruct GGUF model (downloaded only on request)

The integrated pet-expression engine can use `qwen2.5-1.5b-instruct-q4_k_m.gguf` from https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF (revision `91cad51170dc346986eccefdc2dd33a9da36ead9`, 1,117,320,736 bytes, SHA-256 `6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970e434e9407e`). The model weights are **not** bundled with the app or stored in this repository: the app downloads them directly from Hugging Face only after the user's explicit consent on the Pet page and keeps them privately in `~/Library/Application Support/CopilotAgentsMonitoring/LocalModels/`. Qwen2.5 is developed by the Qwen team, Alibaba Cloud, and licensed under the Apache License, Version 2.0 (https://www.apache.org/licenses/LICENSE-2.0; the model repository's `LICENSE` file). This app is not affiliated with or endorsed by the Qwen team or Hugging Face.

## Apple Intelligence

The optional Apple Intelligence pet-expression engine uses Apple's on-device `SystemLanguageModel` through the FoundationModels system framework (macOS 26 or later). No Apple model or framework is bundled; its use is subject to Apple's terms for the operating system.

## three.js (experimental 3D pet)

The optional, experimental 3D pet bundles two unmodified build files of three.js r187 (npm package `three@0.187.0`): `build/three.module.js` (SHA-256 `104f56145899722094556490d787aae0617cc2fc3382f31df02d724ea1aee341`) and `build/three.core.js` (SHA-256 `613e370f76638fdef83926642bf256dc9615684922de1ce1f63a8583e5d78578`), byte-identical to the registry tarball `https://registry.npmjs.org/three/-/three-0.187.0.tgz` (integrity `sha512-Qiu7R+Cmh8CstZsY1uJOSWnVlfo7ZtNLV7mF8Jltk3LB3AtDu9cRZlcnRKkAk8Y4z6KKw35z7Y7Urd7jWY8etA==`), pinned in `ThirdParty/three.pin` and checked by `scripts/verify-three-vendor.sh`. They live with the upstream `LICENSE` in `Sources/CopilotAgentsMonitoring/Resources/Pet3D/vendor/` and are copied into the app's SwiftPM resource bundle. The app never downloads three.js or any 3D asset; the cat model is original procedural code in `pet3d.js`.

Source: https://github.com/mrdoob/three.js (license file: `LICENSE`)

```
The MIT License

Copyright © 2010-2026 three.js authors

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
