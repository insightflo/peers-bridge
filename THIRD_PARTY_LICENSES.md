# Third-Party Licenses

This repository (`peers-bridge`) is licensed under the [GNU Affero General Public License v3.0](./LICENSE) (`Copyright 2026 InsightFlo`). A separate commercial license is available from InsightFlo for use cases that AGPL copyleft does not fit.

Releases up to and including `v0.1.0` were published under the PolyForm Noncommercial License 1.0.0; `v0.2.0` and later are AGPL-3.0.

It includes modified portions of the following third-party open-source software, whose original copyright notices and license terms are preserved below.

---

## claude-peers-mcp

- **Source**: https://github.com/louislva/claude-peers-mcp
- **Affected files**: `broker.remote-hub.ts` (derived from upstream `broker.ts` and type interfaces from `shared/types.ts`)
- **License**: MIT License

```text
MIT License

Copyright (c) 2026 Louis Arge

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

---

## OpenMausBot

- **Source**: https://github.com/milind-soni/OpenMausBot
- **Affected files**: `hubbot_auth.ts`, `hubbot_engine.ts` (dual-auth provider catalog, official-CLI subscription login/device-code parsing, and the autonomous HubBot loop are design-inspired by OpenMausBot)
- **License**: Apache License 2.0

```text
Copyright (c) 2026 OpenMausBot contributors

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
```

Only the official vendor CLI login flows are used (`codex login --device-auth`,
`claude auth login`, `grok login --device-auth`); no browser cookies or
proprietary OAuth intermediates are scraped.
