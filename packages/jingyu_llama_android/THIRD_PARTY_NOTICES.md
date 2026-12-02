# Third-party provenance and license

## llama.cpp b8201 source snapshot

`android/src/main/cpp/llama.cpp-b8201.tar.gz` is a compressed archive of the
unmodified `llama.cpp` directory bundled with pub.dev package
`llama_flutter_android` version 0.2.6, under that package's
`android/src/main/cpp/llama.cpp` path. The package labels this source snapshot
`b8201`. The snapshot contains no independent upstream Git commit metadata, so
this handoff does not claim a commit hash beyond that vendor label.

Archive verification handoff:

- File: `android/src/main/cpp/llama.cpp-b8201.tar.gz`
- Size: **3,775,390 bytes**
- SHA-256: **`fd691e5ff562d7200480c56d181894b31aea5e7a11342b8513e2cc81e6dd03d7`**
- Archive root: `llama.cpp/`
- Included license: `llama.cpp/LICENSE`
- Excluded unsafe wrapper: the sibling `jni_wrapper.cpp` is not archived or
  compiled. Only `jingyu_llama.cpp` and the extracted llama.cpp source are used.

CMake records and enforces the same SHA-256 before extraction. The README also
records it for reviewers and release handoff. If the archive changes, the build
must remain failing until a new source review and all three hash references are
updated intentionally.

## MIT license from the archived llama.cpp/LICENSE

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
