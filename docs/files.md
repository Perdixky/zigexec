# Files, directories, and pipes

**English** · [简体中文](files.zh-CN.md) · [Documentation](README.md)

Use a scoped file view when a single chain can finish the entire transfer. Use an owner when the descriptor needs to outlive that chain.

## Write a file in a scope

This program creates or truncates `notes.txt` in the current directory and writes `hello` followed by a newline. The callback borrows the file and the scope closes it after the write.

```zig
const std = @import("std");
const ex = @import("zigexec");
const File = ex.fs.FileView(*ex.IoUring);

const WriteNote = struct {
    pub fn call(_: @This(), file: File) File.WriteAllAt {
        return file.writeAllAt("hello\n", 0);
    }
};

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const ctx = try ex.IoUring.init(allocator, .{});
    defer ctx.deinit();

    const task = ex.fs.open(ctx, ex.fs.cwd, "notes.txt", .{
        .flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        .mode = 0o600,
    }).letValue(WriteNote, .{}).retire();
    const values = (try task.syncWait(.{})) orelse return;
    std.debug.print("wrote {d} bytes\n", .{values[0]});
}
```

`fs.open` returns a resource-owning sender that delivers a borrowed `FileView` and asynchronously closes it during `.retire()` or outer cleanup. Chain `file.writeAll(bytes).letValue(file.fsync(), .{})` when durability must be verified before completion, or open multiple files in parallel with `ex.whenAll(.{ ex.fs.open(...), ex.fs.open(...) })`.

## Read or write at an offset

| Need | File view |
|---|---|
| Use the current fd position | `readSome`, `writeSome`, `readExact`, `writeAll` |
| Supply an absolute offset | `readAt`, `writeAt`, `readExactAt`, `writeAllAt` |
| Flush changes | `fsync` |

A partial read is normal. Exact reads return `UnexpectedEof` if they reach EOF before filling a nonempty slice. A full write may have modified a prefix before an error or stop. Use the raw fd functions in `ex.io` for existing fds, and pass `io.current_offset` when the current position is intended.

## Work relative to a directory

Borrow a `DirView` from `fs.openDir(ctx, parent, path)` to call `statAt`, `renameAt` or `unlinkAt`. Keep `var cursor = dir.entries(.{ .worker = &worker, .scratch = &scratch })` in stable storage. `cursor.next()` returns a sender of `?fs.Entry`. A null entry marks EOF. Names borrow scratch space until it is refilled. See the [scan example](../tests/async_io.zig).

`fs.openFile` is useful when the fd should outlive the current operation. Take its ticket into an `fs.File(C)` owner in a continuation. A separately opened file can be handed out from an `openDir` chain while the directory itself closes on cleanup. See [I/O handoffs](lifetimes.md#io-handoffs).

## Copy and poll

`pipe.open(ctx, options)` returns a resource-owning sender yielding `(ReadView, WriteView)` and closes any still-open ends during cleanup (use `pipe.openInto(ctx, &reader, &writer, options)` for caller-managed owners). `io.copy(reader, writer, &scratch, .{ .max_bytes = 4096 })` reads into the supplied buffer and writes each portion before reading more. It returns the total byte count. Use `.{}` to copy until EOF. Call `writer.close()` to signal EOF to the reader once buffered data has been consumed.

[The copy algorithm](../src/io/copy.zig) uses `sequenceLast` for one read, one write and the end-of-input check. Each step finishes cleanup before the next one starts, so the read and write can share the same scratch buffer. `repeatUntil` runs these steps until EOF or the byte limit. A reader must return at most the number of bytes requested. A successful `writeAll` must report the full chunk length.

Use `readable` and `writable` to wait for readiness. Another task may consume that readiness before you issue the I/O, so handle `WouldBlock` on nonblocking descriptors.
