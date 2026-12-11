# zigexec 文档

[English](README.md) · **简体中文** · [仓库首页](../README.zh-CN.md)

## 入门

- [快速开始](getting_started.zh-CN.md) — 构建示例、接入已有 Zig 项目、运行第一个 sender。
- [组合 sender](combinators.zh-CN.md) — 传值、恢复错误、等待并发任务和选择调度器。

## 异步 I/O 实战

- [TCP、UDP 和 Unix 套接字](networking.zh-CN.md) — 编写有并发上限的 echo 服务，处理流和报文，解析域名。
- [数据流水线](pipelines.zh-CN.md) — 组合数据源、同步变换与异步写入。
- [文件、目录和管道](files.zh-CN.md) — 在作用域里打开文件、传输数据、枚举目录和复制 fd 数据。
- [定时器、队列和许可](coordination.zh-CN.md) — 给任务设置截止时间、消费周期 tick 和控制背压。

## 接口与实现

- [执行与所有权](lifetimes.zh-CN.md) — 取消、共享 sender、任务作用域和自定义 sender 协议。
- [io_uring 后端](io_uring.zh-CN.md) — 队列大小、reactor 调度、取消语义和集成测试。
- [API 索引](reference.zh-CN.md) — 按命名空间查询入口、结果和常见错误。
- [用普通 sender 承载数据管道](sender-pipeline-proposal.zh-CN.md) — 设计记录与验收条件，包含可续读 echo 与有界队列。
- [性能基准](../benchmarks/README.md) — 测量报告和复现方法。
