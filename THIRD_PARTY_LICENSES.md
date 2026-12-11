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

---

## Built-in HubBot 5-Skill Operating Pack

`hubbot_skills.ts` is a clean-room TypeScript implementation of operating
disciplines whose concepts and principles are published by the following
permissively licensed projects. No upstream source file is copied verbatim;
the attribution below records the design lineage as required by each license.

### pstack — MIT License

- **Source**: https://github.com/cursor/plugins/tree/main/pstack
- **Affected files**: `hubbot_skills.ts` (pstack quality/parallel-execution discipline: root-cause first, blast-radius awareness, explicit verification criteria, concision, reversible work without blocking on a human, lessons encoded in structure)
- **License**: MIT License

```text
MIT License

Copyright (c) pstack contributors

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

### NeverStuck — MIT License

- **Source**: https://github.com/chldbwnstm/NeverStuck
- **Affected files**: `hubbot_skills.ts` (`diagnoseStuckTarget`: stuck-loop escape protocol — shared assumption, competing hypotheses, banned blind knob-tuning, one falsifiable experiment)
- **License**: MIT License

```text
MIT License

Copyright (c) chldbwnstm/NeverStuck contributors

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

### MISTOLOGY — Apache License 2.0

- **Source**: https://github.com/chldbwnstm/mistology
- **Affected files**: `hubbot_skills.ts` (`buildMistologyPreflight`, `supersedeMemory`, verified-only memory columns and `Avoid` isolation semantics)
- **License**: Apache License 2.0

```text
Copyright (c) chldbwnstm/mistology contributors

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

### RRSI — Apache License 2.0

- **Source**: https://github.com/google-research/rrsi
- **Affected files**: `hubbot_skills.ts` (`proposeEvolution`, `decideEvolution`, `hubbot_evolutions` guards: edit budget, SHA-256 tried-set dedupe, critic safety/leakage screen, prune tracking)
- **License**: Apache License 2.0

```text
Copyright (c) Google Research — RRSI contributors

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

### Dreaming

- **Source**: clean-room implementation in this repository (`hubbot_skills.ts`, `runDreamCycle`)
- **License**: AGPL-3.0 (same as this project)
