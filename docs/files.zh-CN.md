# 文件、目录与管道

[English](files.md) · **简体中文** · [文档目录](README.zh-CN.md)

## 在作用域中写文件

程序在当前目录创建或截断 `notes.txt`，写入 `hello` 和一个换行符。回调借用文件视图，写完后由作用域关闭文件。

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

Handler 可以返回一条流水线。需要在完成前进行刷盘时，可以用 `file.writeAll(bytes).letValue(file.fsync(), .{})`。打开或关闭失败经错误通道返回。如果业务和关闭都失败，返回业务错误。

## 按偏移读写

| 需求 | 文件视图入口 |
|---|---|
| 使用 fd 当前读写位置 | `readSome`、`writeSome`、`readExact`、`writeAll` |
| 指定绝对偏移 | `readAt`、`writeAt`、`readExactAt`、`writeAllAt` |
| 刷盘 | `fsync` |

部分读取属于正常结果。精确读取在填满非空 slice 前遇到 EOF 时返回 `UnexpectedEof`。完整写入在出错或停止前可能已修改部分数据。已有裸 fd 可用 `ex.io` 中的函数，并通过 `io.current_offset` 指定当前位置。

## 以目录为基准操作

用 `fs.withDir(ctx, parent, path, handler)` 借用 `DirView`，再调用 `statAt`、`renameAt` 或 `unlinkAt`。枚举时将 `dir.entries(.{ .worker = &worker, .scratch = &scratch })` 交给 `seq.transformEach` 并用 `seq.ignoreAllValues` 等待结束。每个条目名称借用枚举缓冲区直到该项的 sender 完成且清理。[目录测试](../tests/async_io.zig)展示了如何准备 worker 和缓冲区并扫描整个目录。

需要在作用域结束后继续持有文件时，使用 `fs.openFile`。在后续操作中将交接槽取到 `fs.File(C)` owner。在 `withDir` 中独立打开的文件可以取到外部，目录视图仍由作用域管理。参见 [I/O 资源交接](lifetimes.zh-CN.md)。

## 复制与等待就绪

`pipe.open(ctx, &reader, &writer, options)` 在稳定地址上初始化两个 fd owner。 `io.copy(reader.view(), writer.view(), &scratch, .{ .max_bytes = 4096 })` 用给定的缓冲区分块读取，每块写完后再继续读，并返回复制总字节数。传入 `.{}` 可复制到 EOF。关闭管道写端并读完已有数据后，读端进入 EOF。

`readable` 与 `writable` 等待描述符就绪。就绪状态可能被其他任务先消费，非阻塞描述符的后续操作仍需处理 `WouldBlock`。
