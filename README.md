# z-md

Pure-Zig 0.17 **CommonMark 0.31.2** ([spec.commonmark.org/0.31.2](https://spec.commonmark.org/0.31.2/)) parser, AST, HTML5 renderer, and zero-libc C-ABI v1 library (`libzmd`).

## Features
- 100% pure Zig 0.17, zero external C dependencies, zero-libc static musl compatible.
- Full 2-phase CommonMark 0.31.2 algorithm (Block Structure + Inline Delimiter Stack + HTML5 Entities).
- Validated against the official CommonMark 0.31.2 `spec.json` conformance suite (`652` test cases).
- Stable C-ABI v1 (`include/zmd.h`) with 14 precompiled targets (9 static + 5 dynamic).

## Quick Start

```bash
zig build test
zig build test-spec
```
