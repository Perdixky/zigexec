# Files, directories, and pipes

**English** · [简体中文](files.zh-CN.md) · [Documentation](README.md)

Use a scoped file view when a single chain can finish the entire transfer. Use an owner when the descriptor needs to outlive that chain.

## Write a file in a scope

This program creates or truncates `notes.txt` in the current directory and writes `hello` followed by a newline. The callback takes the file handle and schedules an asynchronous close after the write.

```zig
const std = @import("std");
const ex = @import("zigexec");
const File = ex.fs.FileView(*ex.IoUring);

const cleanup = ex.execution.cleanup;
const WriteNote = struct {
    const Handle = ex.protocol.sender.ValueOf(ex.fs.Open(*ex.IoUring));
    handle: Handle = undefined,

    pub fn call(self: *@This(), file: Handle) cleanup.OnDeinit(Handle.closeAsync).LetValue(File.WriteAllAt, .{}) {
        self.handle = file;
        const write = self.handle.view().writeAllAt("hello\n", 0);
        return cleanup.onDeinit(&self.handle, Handle.closeAsync).letValue(write, .{});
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
    const values = (try task.syncWait(.{ .allocator = allocator })) orelse return;
    std.debug.print("wrote {d} bytes\n", .{values[0]});
}
```

`fs.open` uses the environment allocator to create a stable file owner and transfers its handle. `letValue` transfers the handle to the callback. The explicit `onDeinit` action calls `Handle.closeAsync` after write cleanup, including on failure or stop. To keep a file across operations, take the handle from `syncWait` and drive `handle.closeAsync()` when done.

## Read or write at an offset

| Need | File view |
|---|---|
| Use the current fd position | `readSome`, `writeSome`, `readExact`, `writeAll` |
| Supply an absolute offset | `readAt`, `writeAt`, `readExactAt`, `writeAllAt` |
| Flush changes | `fsync` |

A partial read is normal. Exact reads return `UnexpectedEof` if they reach EOF before filling a nonempty slice. A full write may have modified a prefix before an error or stop. Use the raw fd functions in `ex.io` for existing fds, and pass `io.current_offset` when the current position is intended.

## Work relative to a directory

Use `fs.openDir(ctx, parent, path).letValue(handler, args)` to take ownership of the directory handle. Use `handle.view()` to call `statAt`, `renameAt` or `unlinkAt`. Keep `var cursor = dir.entries(.{ .worker = &worker, .scratch = &scratch })` in stable storage. `cursor.next()` returns a sender of `?fs.Entry`. A null entry marks EOF. Names borrow scratch space until it is refilled. See the [scan example](../tests/async_io.zig).

For a caller-managed `fs.File(C)`, use `fs.openFile` and call `ticket.take(&owner)` on its mutable result. Free an unused ticket with `deinit()`.

## Copy and poll

`pipe.open(ctx, options)` transfers two handles. Take both in `letValue(handler, args)` and explicitly schedule a close for each end (use `pipe.openInto(ctx, &reader, &writer, options)` for caller-managed owners). `io.copy(reader, writer, &scratch, .{ .max_bytes = 4096 })` reads into the supplied buffer and writes each portion before reading more. It returns the total byte count. Use `.{}` to copy until EOF. Call `writer.close()` to signal EOF to the reader once buffered data has been consumed.

[The copy algorithm](../src/io/copy.zig) uses `sequenceLast` for one read, one write and the end-of-input check. Each step finishes cleanup before the next one starts, so the read and write can share the same scratch buffer. `repeatUntil` runs these steps until EOF or the byte limit. A reader must return at most the number of bytes requested. A successful `writeAll` must report the full chunk length.

Use `readable` and `writable` to wait for readiness. Another task may consume that readiness before you issue the I/O, so handle `WouldBlock` on nonblocking descriptors.
