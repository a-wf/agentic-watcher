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
