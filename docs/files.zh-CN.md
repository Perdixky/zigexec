# 文件、目录与管道

[English](files.md) · **简体中文** · [文档目录](README.zh-CN.md)

在一条调用链中完成读写时，可以借用文件视图。如果描述符需要在调用链结束后继续使用，请保留文件所有者。

## 在作用域中写文件

程序在当前目录创建或截断 `notes.txt`，写入 `hello` 和一个换行符。回调接管文件句柄，并指定在写操作清理后异步关闭文件。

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

`fs.open` 用环境分配器创建地址稳定的文件对象并移交句柄。`letValue` 把句柄移交给回调。`onDeinit` 在写操作清理后调用 `Handle.closeAsync`，写入失败和取消也会走这条路径。若需跨操作持有文件，可直接取走 `syncWait` 返回的句柄，用完执行 `handle.closeAsync()`。

## 按偏移读写

| 需求 | 文件视图入口 |
|---|---|
| 使用 fd 当前读写位置 | `readSome`、`writeSome`、`readExact`、`writeAll` |
| 指定绝对偏移 | `readAt`、`writeAt`、`readExactAt`、`writeAllAt` |
| 刷盘 | `fsync` |

部分读取属于正常结果。精确读取在填满非空 slice 前遇到 EOF 时返回 `UnexpectedEof`。完整写入在出错或停止前可能已修改部分数据。已有裸 fd 可用 `ex.io` 中的函数，并通过 `io.current_offset` 指定当前位置。

## 以目录为基准操作

用 `fs.openDir(ctx, parent, path).letValue(handler, args)` 接管目录句柄，再通过 `handle.view()` 调用 `statAt`、`renameAt` 或 `unlinkAt`。把 `var cursor = dir.entries(.{ .worker = &worker, .scratch = &scratch })` 保存在稳定地址。`cursor.next()` 返回发送 `?fs.Entry` 的 sender，null 表示结束。条目名称借用 scratch，下次填充时失效。参见[目录遍历示例](../tests/async_io.zig)。

如果由调用方提供 `fs.File(C)`，用 `fs.openFile`，对可变结果调用 `ticket.take(&owner)`。未取走的票据需调用 `deinit()`。

## 复制与等待就绪

`pipe.open(ctx, options)` 移交两个句柄。用 `letValue(handler, args)` 接管两个句柄，对每一端显式安排关闭（外部托管可用 `pipe.openInto(ctx, &reader, &writer, options)`）。`io.copy(reader, writer, &scratch, .{ .max_bytes = 4096 })` 用给定的缓冲区分块读取，每块写完后再继续读，并返回复制总字节数。传入 `.{}` 可复制到 EOF。调用 `writer.close()` 关闭管道写端并读完已有数据后，读端进入 EOF。

[复制算法](../src/io/copy.zig) 用 `sequenceLast` 依次执行读取、写入和结束判断。每一步清理完成后才会启动下一步，读写可以共用同一个 scratch 缓冲区。`repeatUntil` 重复这一轮，直到遇到 EOF 或达到字节上限。自定义 reader 返回的字节数不能超过请求长度，`writeAll` 成功时必须返回整块数据的长度。

`readable` 与 `writable` 等待描述符就绪。就绪状态可能被其他任务先消费，非阻塞描述符的后续操作仍需处理 `WouldBlock`。
