# zmc - Comment-Driven Static Analyzer for Zig

A practical static analyzer that uses structured doc-comments to enforce Rust-like ownership and borrowing guarantees in Zig code, without modifying the Zig compiler or breaking compatibility with standard Zig tools.

## Features

- **@move**: Marks types as affine (move-only)
- **@consumes**: Marks functions that consume their arguments
- **@borrows**: Tracks shared vs mutable borrows and lifetimes
- **@unsafe**: Whitelists low-level operations with audit reasons

## Usage

```bash
zig build-exe src/main.zig -O ReleaseSafe
./main src/sample.zig
```

## Example

```zig
const std = @import("std");

/// @move
pub const SafeBuffer = struct {
    len: usize,

    /// @consumes(self)
    pub fn deinit(self: SafeBuffer) void {
        _ = self;
    }
};

pub fn main() void {
    var buf = SafeBuffer{ .len = 16 };
    buf.deinit();  // OK: consumed
    // buf.len;    // ERROR: use after move
}
```

## Test Cases

See `src/sample.zig` for test cases covering:
- Valid ownership lifecycle
- Use-after-move bugs
- Double-consume bugs
- Unconsumed @move leaks

## Status

MVP scaffold - core analyzer logic needs Zig 0.17.1 API adjustments for file I/O and AST traversal.
