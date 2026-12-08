# InventoryRag · .NET 10 本地化 RAG / Agent 学习项目

21 天，从零到「可验收、可评测」的离线项目清单问答系统。

- **语料**：一堆项目的 `README.md` 清单（模块、负责人、运行时版本、依赖、状态）
- **语言/运行时**：C# 13 / .NET 10 (LTS)
- **存储**：SQL Server 2025（原生 `VECTOR(1024)` + `VECTOR_DISTANCE` + 全文索引）
- **推理**：**你自己写的模型服务** —— ASP.NET Core 进程内跑 LLamaSharp（GGUF）+ ONNX Runtime，对外暴露自定 HTTP 契约；不接任何云平台 SDK / API
- **硬件**：32 GB RAM + RTX 5060 8 GB

## 从这里开始

| 文档 | 作用 | 什么时候读 |
|---|---|---|
| [docs/00-21天路线总览.md](docs/00-21天路线总览.md) | 目标、周节奏、里程碑、每日一览表 | 第 0 天，通读一遍 |
| [docs/01-技术选型与本地化架构.md](docs/01-技术选型与本地化架构.md) | 三进程架构、模型服务契约、显存预算、降级预案 | 第 1 天前 |
| [docs/02-逐日执行手册.md](docs/02-逐日执行手册.md) | 每天：学什么 / 写什么 / 怎么算完成 | 每天开工前 |
| [docs/03-验收标准与评测方案.md](docs/03-验收标准与评测方案.md) | 指标定义、及格线、评测集规范、答辩清单 | 第 1 天 + 第 15/21 天 |
| [docs/04-项目骨架与接口契约.md](docs/04-项目骨架与接口契约.md) | 目录结构、C# 接口、模型服务 API、DDL | 第 1 天搭骨架时 |
| [sql/01-schema.sql](sql/01-schema.sql) | 可直接执行的建库脚本 | 第 1 天 |
| [eval/golden.sample.jsonl](eval/golden.sample.jsonl) | 评测集样例（照此格式扩到 100+ 条） | 第 14 天 |

## 一分钟理解这个项目

> 输入是几十个仓库的 README（`| 项目 | 负责人 | .NET | 状态 |` 这种表，或 `- order-service: net8.0, @alice` 这种列表）。
> 用户问「还有哪些项目在 .NET 8 上？」「谁维护 billing-api？」「X 依赖的 Newtonsoft.Json 是什么版本？」
> 系统**只依据文档回答**并给出引用；版本、负责人、状态这类结构化事实走**抽取表 + 参数化工具**，不靠模型心算；
> 每个回答都能被 `dotnet run --project src/InventoryRag.Eval` 打分，且可与上一版对比。

## 关键设计取舍（先看这四条）

1. **三个进程**：SQL Server（存储）+ `InventoryRag.ModelServer`（GPU 推理，你自己写）+ `InventoryRag.Api`（检索/编排/生成）。
   模型服务独立，换来：模型常驻显存、单飞（单请求串行）保护、崩溃隔离、可被多个客户端复用 —— 这也是生产形态。
2. **双通道**：README 正文 → 向量 + 全文混合检索；清单事实 → 抽取成 `Projects` / `ProjectDependencies` 表。
   纯向量 RAG 回答不了「哪些项目还在 .NET 8」，这是本项目最重要的设计点。
3. **不给模型手搓 SQL**：Agent 的工具是参数化白名单查询（`query_projects`），不是 `run_sql(text)`。
4. **评测是产品的一部分**：Eval 项目与主程序同仓，指标、baseline、回归门禁在第 14 天前就绪，不是最后补。

## 快速开始（第 1 天做完这些）

```powershell
# 1) 数据库（二选一：Docker，或本机装 SQL Server 2025 Developer，见 docs/02 Day 0）
Copy-Item .env.example .env       # 改密码
docker compose up -d sqlserver
sqlcmd -S localhost,1433 -U sa -P '<你的密码>' -C -i sql/01-schema.sql

# 2) 模型（放 models/，已 gitignore，sha256 写进 manifest.json）
#    Qwen3-4B-Instruct-2507-Q4_K_M.gguf / bge-m3-int8.onnx / bge_m3_tokenizer.onnx / bge-reranker-v2-m3.onnx

# 3) 三进程
dotnet run --project src/InventoryRag.ModelServer   # :5090  GPU，常驻
dotnet run --project src/InventoryRag.Api           # :5080
dotnet run --project src/InventoryRag.Cli -- doctor
```

> 命令、目录、接口以 [docs/04](docs/04-项目骨架与接口契约.md) 为准；本 README 只做索引。
