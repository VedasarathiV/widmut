# Third-party notices

Widmut bundles the following third-party software:

* **Mole engine** (`Vendor/engine`): GNU General Public License v3.0. Its license is included as `engine/LICENSE` in the app bundle and in the source repository.
* **Sparkle** (2.10.0): MIT License. The complete upstream license is included as `Sparkle-LICENSE.txt` in the app bundle and is available at `https://github.com/sparkle-project/Sparkle/blob/2.10.0/LICENSE`.
* **Apple Unified Asset Framework bridge** (`Sources/UAF`): based on the MIT-licensed implementation in [RemoveMacAI](https://github.com/omlahore/RemoveMacAI) by Om Lahore and the UAF mapping work in [pared](https://github.com/4evy/pared) by 4evy. The bridge only calls Apple’s private asset service; it does not bundle Apple framework code.
* **Apple Intelligence profile** (`Sources/Widmut/Features/AppleAIProfile.swift`): the feature catalog, restriction keys and download-block profile design are ported from the MIT-licensed [RemoveMacAI](https://github.com/omlahore/RemoveMacAI) (`Catalog.swift`, `Profile.swift`), itself built on [pared](https://github.com/4evy/pared).

The MIT license for the UAF bridge attribution:

```text
MIT License

Copyright (c) 2026 omlahore
Copyright (c) 2026 4evy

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

Widmut itself is licensed under GNU GPL v3.0; see `LICENSE`.
