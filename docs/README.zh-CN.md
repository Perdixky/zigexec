# zigexec 文档

[English](README.md) · **简体中文** · [仓库首页](../README.zh-CN.md)

第一次使用可以从[快速开始](getting_started.zh-CN.md)运行一个完整程序。查函数和返回类型请看 [API 索引](reference.zh-CN.md)。v0.2.0 之后的接口变化见[升级指南](migration.zh-CN.md)。

## 跟踪一个值

1. [组合 sender](combinators.zh-CN.md)，学习传值、错误恢复和并发汇合。
2. 用 `take(5).chunk(3)` [搭建数据流水线](pipelines.zh-CN.md)，再用 `through` 在分批前逐项变换。
3. [跟踪所有权](lifetimes.zh-CN.md)，从连接开始，到最后一次清理回调结束。

## 按场景选指南

| 要做的事 | 指南 |
|---|---|
| 接受连接、选择帧格式、复用缓冲区 | [网络](networking.zh-CN.md) |
| 处理短读、枚举目录、在描述符之间复制字节 | [文件、目录与管道](files.zh-CN.md) |
| 设置超时、限制会话数、给队列设置容量 | [定时器、队列与许可](coordination.zh-CN.md) |
| 调整队列大小、转移耗时任务、排查初始化失败 | [io_uring 后端](io_uring.zh-CN.md) |

## 验证行为

可以直接读[示例](../examples/)和[所有权测试](../tests/ownership.zig)，也可以按[基准说明](../benchmarks/README.md)复现实测结果。[队列对比](../benchmarks/results/2026-12-12-owned-pipeline.md)列出了每种配置下的载荷、连接数、吞吐量和尾延迟。

## 设计记录

[网络接口设计](network-api-plan.zh-CN.md)和[数据流水线提案](sender-pipeline-proposal.zh-CN.md)保留了设计过程。当前接口以 [API 索引](reference.zh-CN.md)为准。
