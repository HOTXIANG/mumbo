# Third-Party Notices

This repository includes or depends on third-party software whose licenses
require retaining copyright notices and/or noting local modifications.

---

## `nnnoiseless` (`=0.5.2`, `BSD-3-Clause`)

Used optionally in `core/crates/mumbo-voice` when built with
`--features neural-ns-rnnoise` (enabled in Windows and Linux release builds).

```text
Copyright (c) 2020, Joe Neeman
Copyright (c) 2017, Mozilla
Copyright (c) 2007-2017, Jean-Marc Valin
Copyright (c) 2005-2017, Xiph.Org Foundation
Copyright (c) 2003-2004, Mark Borgerding

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions
are met:

- Redistributions of source code must retain the above copyright
notice, this list of conditions and the following disclaimer.

- Redistributions in binary form must reproduce the above copyright
notice, this list of conditions and the following disclaimer in the
documentation and/or other materials provided with the distribution.

- Neither the name of the Xiph.Org Foundation nor the names of its
contributors may be used to endorse or promote products derived from
this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
``AS IS'' AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL THE FOUNDATION
OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

---

## `webrtc-sys` (`=0.4.2`, `Apache-2.0`, locally patched)

Vendored at `core/vendor/webrtc-sys/` (Copyright 2025 LiveKit, Inc.,
licensed under the Apache License, Version 2.0) and referenced via
`[patch.crates-io]` in `core/Cargo.toml`.

Local modifications add a WebRTC `CustomProcessing` capture post-processing
hook and software noise-suppression toggle, and disable the 16 kHz Windows
built-in DMO echo canceller so capture remains at 48 kHz with WebRTC AEC3.
See `core/vendor/webrtc-sys/MUMBO_PATCH.md` for the full list of changes and
`core/vendor/webrtc-sys/NOTICE.md` for upstream third-party notices.
