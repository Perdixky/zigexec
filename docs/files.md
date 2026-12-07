# Files, directories, and pipes

**English** · [简体中文](files.zh-CN.md) · [Documentation](README.md)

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

    const task = ex.fs.withFile(ctx, ex.fs.cwd, "notes.txt", .{
        .flags = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true },
        .mode = 0o600,
    }, WriteNote{});
    const values = (try task.syncWait(.{})) orelse return;
    std.debug.print("wrote {d} bytes\n", .{values[0]});
}
```

A handler can return a pipeline. For example, use `file.writeAll(bytes).letValue(file.fsync(), .{})` if successful completion should include a flush. Opening or closing failures appear in the error channel. A handler failure remains the result if closing also fails.

## Read or write at an offset

| Need | File view |
|---|---|
| Use the current fd position | `readSome`, `writeSome`, `readExact`, `writeAll` |
| Supply an absolute offset | `readAt`, `writeAt`, `readExactAt`, `writeAllAt` |
| Flush changes | `fsync` |

A partial read is normal. Exact reads return `UnexpectedEof` if they reach EOF before filling a nonempty slice. A full write may have modified a prefix before an error or stop. Use the raw fd functions in `ex.io` for existing fds, and pass `io.current_offset` when the current position is intended.

## Work relative to a directory

Use `fs.withDir(ctx, parent, path, handler)` and borrow the resulting `DirView`. Call `statAt`, `renameAt`, or `unlinkAt` on the view. For enumeration, call `dir.entries(.{ .worker = &worker, .scratch = &scratch })` and pass the sequence and an item sender adaptor to `seq.transformEach`. Use `seq.ignoreAllValues` to await completion. Names borrow the enumeration buffer until each handler has completed and cleaned up. The [directory test](../tests/async_io.zig) shows a complete scan with a worker and scratch storage.

`fs.openFile` is useful when the fd should outlive the current scope. Take its ticket into an `fs.File(C)` owner in a continuation. A separately opened file can be handed out of `withDir`. The directory view itself remains scoped. See [I/O handoffs](lifetimes.md#io-handoffs).

## Copy and poll

`pipe.open(ctx, &reader, &writer, options)` initializes two fd owners at stable addresses. `io.copy(reader.view(), writer.view(), &scratch, .{ .max_bytes = 4096 })` reads into the supplied buffer and writes each portion before reading more. It returns the total byte count. Use `.{}` to copy until EOF. Close the write end of a pipe to allow its reader to see EOF once buffered data has been consumed.

Use `readable` and `writable` to wait for readiness. Another task may consume that readiness before you issue the I/O, so handle `WouldBlock` on nonblocking descriptors.
