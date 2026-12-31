# 技术路线与功能评估

## 技术决策

继续使用 **SwiftUI 原生 App、Python 子进程、SQLite 本地队列**。这条路线能复用 macOS 的窗口、文件选择、钥匙串和机构登录会话，并保留已验证的 Python 论文来源与 PDF2zh 集成。桌面 App 与 Python 通过标准输入输出通信，常规操作按需启动进程。最低目标系统保持 macOS 13，因此当前 SwiftUI 应用状态继续使用 `ObservableObject`。 [Apple SwiftUI 数据管理](https://developer.apple.com/documentation/swiftui/managing-model-data-in-your-app/)

| 范围 | 技术和责任 |
| --- | --- |
| 原生界面 | SwiftUI 负责窗口、查找、队列和设置。AppKit 负责应用生命周期、文件选择和打开外部链接。 |
| 应用层 | `Workspace` 拥有应用状态，协调查找、批处理、取消、恢复和机构窗口。它根据命令结果更新队列。 |
| 领域层 | `Paper`、`QueueJob` 和机构入口类型承载稳定的数据及规则，可在没有网络、浏览器或文库的环境下构造。 |
| 基础设施 | `QueueStore` 持久化任务。独立的 `WorkerProcess` 处理进程及管道。WebKit 管理认证会话，PDFKit 校验机构下载。 |
| Python Worker | 负责题录检索、全文获取、Zotero 本地 API 写入和 PDF2zh 调度。外部服务优先走现成接口。 |
| 构建和分发 | `build.sh` 用 CLI 工具构建并签名 Apple Silicon 程序包。当前开发机使用 Command Line Tools。正式分发时将相同目录映射到 Xcode macOS App target，并接入 Developer ID、Hardened Runtime 和公证。 [Apple 项目目录管理](https://developer.apple.com/documentation/xcode/managing-files-and-folders-in-your-xcode-project) · [Apple macOS 公证](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) |

```mermaid
flowchart LR
    UI["SwiftUI 窗口"] --> App["Workspace"]
    App --> Queue[("SQLite 任务队列")]
    App <-->|"JSON / JSON Lines"| Worker["Python Worker"]
    App --> Browser["WebKit 机构会话"]
    Browser -->|"核验后的本地 PDF"| App
    Worker --> Sources["题录与开放全文来源"]
    Worker --> Zotero["Zotero 本地 API"]
    Worker --> PDF2zh["PDF2zh 本地服务"]
    PDF2zh --> DeepSeek["DeepSeek"]
```

## v1.25 批量与修复模块

- `BulkInput` 负责输入规范化、去重和标识匹配。`BulkRow` 仅从本行最终结果生成可选的版本。单条查找的 `SearchSession`、预览选择和本地文件不会传入批量入队。
- `Workspace` 持有 `BulkLookup`。批量检索最多占用两个短期只读 `WorkerSession`，进度直接更新批量页。取消后排空待查项，停止进程，退出时等待清理。搜索词、来源凭据和未确认结果不写入队列。
- `Workspace+Bulk` 按用户的确认快照复核文库、分类和选项。批量检索使用 `EnqueuePlan.prepare(appendOnly: true)` 和 `QueueRepository.insertNew`。批量修复仅更新原任务，调用 `QueueRepository.save`。两者在后台事务成功后再发布 UI 状态。
- `RepairPolicy` 负责归类、恢复约束和重试转换。修复中心与原队列共用同一批持久化任务。机构认证继续交给 WebKit，翻译核对继续使用 Worker 的附件校验、回执和缓存。

## 当前功能

| 功能 | 现有实现 | 适用范围 |
| --- | --- | --- |
| 查找与选源 | 来源包括自动、Crossref、OpenAlex、DBLP、OpenReview、arXiv 和中国知网。自动题名查询并行合并 Crossref、OpenAlex 和 arXiv，普通 DOI 自动查询 Crossref 和 OpenAlex。题名、DOI、arXiv 和论文 URL 可作为输入。 | 会议与年份是排序提示。知网在应用内打开网页查询。 |
| 下载与校验 | Worker 尝试论文页、已知出版来源和开放版本。支持 CVF 会议录匹配、ACM 题录链接、arXiv 和 OpenAlex 开放位置。 | 下载受站点权限与文件格式影响。网络、机构、本地和已有原文均校验结构、页数与首页标识。标识冲突拦截，无法核实时由用户预览确认。 |
| IEEE 和知网机构访问 | 校园直连和开放版本查询完成后，队列将已识别的论文链接交给后台 WebKit。需要验证时显示当前 WebView。认证返回后继续读取站点公开提供的 PDF 入口，校验全文并回到原队列项。 | IEEE 支持官方论文页和学校直达模板。知网自动阶段需要已知的官方论文详情页。学校订购范围、验证方式和页面提供的文件格式决定全文可用性。 |
| Zotero 归档 | 读取层级分类，按 DOI、arXiv 或可核对的题名查重，写入父条目并挂载附件。根据可信的出版记录或 PDF 信息生成如 `ICCV2023` 的标签。 | 当前写入 Zotero 10+ 的本机个人文库，需要本机写入授权。挂载失败后可通过原任务补传。 |
| 批处理 | 串行执行、当前篇后暂停、单篇重试、补传 PDF、显示阶段与失败原因，保存 IEEE 直连原因和最终来源。 | 立即处理与批量任务共享 SQLite 队列。条目键、附件状态和翻译任务信息写入成功后才继续。重开应用后，将上次仍运行的任务标记为已中断。 |
| 翻译 | 支持仅原文、单语、双语、单语加双语。批处理中复用 PDF2zh 服务或启动并清理临时实例。 | 翻译依赖单独配置的本机 PDF2zh 和 DeepSeek。重试核对服务目录、原文摘要、输出模式和任务身份。无法找回时需要明确选择重新翻译。 |
| 设置 | 跟随系统、浅色和深色外观，Zotero 连接测试，知网和 IEEE 机构入口，OpenAlex 密钥。 | 密钥与学校网页登录会话通过各自的现有机制保存。 |

## v1.19 模块边界

| 模块 | 负责 | 不在这里处理 |
|---|---|---|
| Domain | Paper、SourcePolicy、QueueJob、QueueRepository、EnqueuePlan、QueueSummary、QueueSearch | SwiftUI、WebKit、SQLite、子进程 |
| Application / SearchSession | 候选、勾选、上传文件与选中文献的绑定 | 网络、磁盘写入 |
| Application / QueueCoordinator | 恢复、阶段转换、区分持久化变更与进度刷新、批次汇总 | 窗口和进程操作 |
| Application / Workspace | 持有界面状态，按 Lookup、Queue、Institution、Worker 分文件适配，先提交变更再回执 | 不直接解析消息字段或操作钥匙串 |
| Infrastructure | WorkerSession 管理一次执行和终止回调，WorkerProcess 读写管道，WorkerMessage 解析协议，QueueStore 实现仓储，OpenAlexCredentials 管理密钥 | 论文排名、任务业务转换 |
| Worker / literature | records 定义题录，policy 定义来源约束，providers 适配索引，discovery 查询与排序，websites 解析论文页面，transport 请求，acquisition 编排回退，validation 校验 PDF | 禁止依赖队列、翻译、Zotero 或本地状态 |
| Worker / translation | client 读写本机接口，service 启停与检测，progress 处理引擎事件，diagnostics 生成诊断 | 不接触 Zotero 文库 |
| Worker 顶层 | worker.py 串联任务和回执，translator.py 控制翻译与恢复，zotero_local.py 处理文库，local_storage.py 提供原子写入 | paper_sources.py 仅保留脚本兼容入口 |

### 查找和入库的边界

- `Workspace+Lookup` 和 `Workspace+Worker` 各持有一个 WorkerSession。只读查找可以与当前批次同时执行。SQLite 写入和 Zotero 修改仍然串行，下一批须单独启动。取消查找不会取消队列。退出时两条执行路径均结束才答复系统。
- `literature/editions.py` 负责分组。相同标识或规范化标题与首位作者均相同的记录可以并列展示。不同出版 DOI 或不同 arXiv 编号不合并。单个候选可包含多个来源选项，选中的是一整条记录。多版本选择和 arXiv 记录绑定下载目标。普通单来源检索仍支持开放全文回退。
- `literature/providers.py` 解析 arXiv 撤回声明，下载前复核存量预印本的详情页。`literature/validation.py` 先查冲突，再检查论文标识和题名。没有强证据时可人工核对 PDF。附件备注记录指定版本的来源摘要，防止复用其他版本。
- `InstitutionPolicy` 校验学校入口和浏览器导航。公开获取使用单独的 HTTP 客户端，逐跳检查地址及解析结果并连接已核验地址。公开连接保留原始 TLS 主机名，不继承 shell 中的代理。学校网页代理应从机构入口进入。
- `EnqueuePlan` 对用户点击时的题录、分类、输出和队列取快照，在后台判重并计算新增与换源记录。提交后只合并本次变化，保留执行中任务的进度。检索终态先于入队写入返回时，保留第一次核对结果，忽略进程退出的空结果。
- `QueueSummary` 汇总状态数量。队列搜索在本地后台执行，输入停顿 140 毫秒后匹配所有关键词。新查询取消旧计算，按任务 ID 与当前状态筛选取交集。
- `QueueStore` 按记录解码。异常记录留在原表，清空只删除正常记录。异常记录可能引用机构暂存文件，因此存在隔离记录时保留该目录。恢复写入失败可只读导出。编辑操作只有写入成功后才关闭草稿。

### 修改和验收

1. 增加检索源时先写题录适配，再接入 discovery 和来源菜单。将“检索题录”和“允许取得全文”分开决策。OpenReview 只允许明确查询公开题录，按论坛 ID 独立展示，禁止生成标签或全文链接，自动检索排除该来源。Swift 与 Worker 各自拦截旧记录。
2. 队列阶段变更先覆盖 QueueCoordinator 的输入输出，再测试 SQLite 回执。进度刷新可仅更新内存，关键回执须等待保存。持久化结构保持旧版兼容。
3. 协议变更同步更新 WorkerMessage、Python 请求校验与接口文档。可选字段保持向后兼容，有破坏性的字段变化要升级版本。
4. 测试中包含检索包依赖约束。构建保持 Python 包层级，测试子进程也使用 -B。分发以最终 ZIP 的全新解压副本为准，测试前后分别验签。

## 后续演进顺序

| 优先级 | 现状和风险 | 下一步及验收 |
| --- | --- | --- |
| P0 | Apple Silicon 安装包内置 arm64 Worker 运行时，PDF2zh 服务目录可配置。翻译使用所选安装的独立引擎。 | 保持无外部 Python 的查找和入库回归覆盖。 |
| P2 | 源码使用独立的 Git 仓库。产物采用手动构建和本地签名，构建产物与本地数据在 Git 的忽略范围内。 | 正式发布时引入 macOS 构建流水线、Developer ID 签名和公证，保留安装及从上一版本升级测试。 |

## 中断与恢复

- `QueueRestorePlan` 使用当前文库、分类和队列修订号生成合并预览。确认后通过只插入的 SQLite 事务保存。重新打开当前队列时保留本机回执，外部备份恢复时只允许本机可信记录用于重新连接。
- `QueueSummary` 按运行中任务的状态增减计数。主界面使用 UUID 索引定位行，查询和筛选在后台进行。换源、重试和补传在后台提交，成功后发布对应行。
- 翻译提交使用 `PDFBody` 逐段编码，维持 PDF2zh 原请求协议。当前 Worker 仍持有原始 PDF，服务端仍会解析完整 JSON。

- 取消时先向 Worker 发送终止信号，4 秒后清理仍在运行的 Worker 和已核对进程启动时间的子进程。界面在 6 秒后兜底结束等待。外部已启动的 PDF2zh 服务不属于应用的子进程。
- 标准错误仅在内存中保留末尾 8 KiB，用户界面只显示已知异常类别。退出后读取管道有时间上限，避免子进程持有管道导致退出卡住。
- 翻译提交前先保存随机文件名前缀和原文摘要，收到响应后保存任务编号。恢复时先查活动任务与历史。译文通过文件名前缀、类型、结构、页数和占位文本检查后再保存。待挂载缓存附带校验值，挂载完成后删除。

## 本次验证

Swift 检查覆盖旧队列 JSON 解码、任务状态持久化、Python 请求传输、中文事件顺序与子进程退出。Python 回归覆盖题录适配、权限失败、开放全文回退、Zotero 模拟入库、队列暂停、PDF2zh 更新选择和翻译进度。安装包验证 arm64 主程序、内置 Python 与 App 签名。
