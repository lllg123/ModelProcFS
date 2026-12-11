# ModelProcFS

> Linux `/proc` 进程快照的排除法时序分析引擎 — MoonBit 实现

[![CI](https://github.com/lllg123/modelprocfs/actions/workflows/ci.yml/badge.svg)](https://github.com/lllg123/modelprocfs/actions/workflows/ci.yml)

ModelProcFS 将 Linux `/proc` 进程数据抽象为强类型模型，核心区分点是**排除法时序分析引擎**：对多个连续快照中父子进程的失败时序进行三级裁决（SameWindow / PlausibleCascade / Excluded），不做正向因果断言，仅报告哪些假说可被排除、哪些不能被排除。

## 安装

```
moon add lllg123/modelprocfs
```

## 快速开始

```moonbit
let tree = @modelprocfs.ProcTree::new()
tree.add_process(@modelprocfs.Process::new(
  pid=1, ppid=0, name="systemd", state=@modelprocfs.ProcessState::Sleeping,
  threads=1, vm_size_kb=102400, vm_rss_kb=8192,
))
let text = @modelprocfs.serialize_status(
  tree.query(@modelprocfs.ProcessFilter::new())[0]
)
```

```
moon run cmd/main
```

## 核心推理：排除法时序分析

```
T1: parent(R) child(R)   T2: parent(Z) child(R)   T3: parent(Z) child(Z)
```

`backtrack_timeseries()` 在多快照间追踪每对父子进程的首次失败时刻：

```moonbit
let s1 = @modelprocfs.ProcFSSnapshot::new(captured_at="T1", tree)
// ... modify tree for T2, T3 ...
let report = @modelprocfs.backtrack_timeseries([s1, s2, s3])
println(report.narrative())
// PLAUSIBLE CASCADE: pid 10 parent R→Z @t=1 → pid 11 child R→Z @t=2
```

输出三级裁决：
- **SameWindow** — 父子在同一快照间隔内失败，级联与外因无法区分
- **PlausibleCascade** — 父子先后跨窗口失败，与级联一致但不排除独立事件
- **Excluded** — 子失败而父健康，或子先于父失败，级联被排除

## 模块

| 模块 | 功能 |
|------|------|
| `model.mbt` | `Process`（8 状态）、`ProcessIdentity(pid, start_ticks)` — PID 复用检测 |
| `fd.mbt` / `memory.mbt` | `FdType`（9 种）、`FileDescriptor`、`MemPerms`、`MemoryMap` |
| `node.mbt` / `tree.mbt` | ProcFS 文件树、进程增删/路径解析/查询过滤 |
| `serialize_*.mbt` / `parser.mbt` | /proc 文本格式双向转换，往返测试 |
| `snapshot.mbt` | 身份感知 `diff_snapshots()`、PID 复用检测 |
| **`forensics.mbt`** | **排除法时序分析：SameWindow / PlausibleCascade / Excluded** |
| `detect.mbt` | 状态机违规、单调内存泄漏、僵尸进程超时 |
| `aggregation.mbt` | `SystemStats` 聚合统计 |

## 构建与测试

```bash
moon check --target all --deny-warn
moon test --target all --deny-warn
moon fmt
```

## 许可证

Apache-2.0