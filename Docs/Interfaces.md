# Find Paper 接口清单

本文记录当前代码支持的接口。Swift 层启动本机 Worker，Worker 没有常驻 HTTP 服务。只有 Zotero 和 PDF2zh 使用本机 HTTP，机构登录由 WebKit 管理。

## v1.25.2 写入与翻译阶段

- 新增队列阶段 `validate_collection`。下载后通过 `GET /api/users/0/collections/{key}` 单独核对目标分类。HTTP 404、405、501 时丢弃预取列表，重新读取分类。分类或条目核对失败时不发出 `file`。写入前仍需等应用保存 `file` 并应答。
- 新队列任务在 `prepare_translation` 阶段检查环境。翻译记录中的 `submitting` 在 HTTP 提交前保存并等待应答，非空回执或需要核对的事件会将阶段切换到 `translate`。收到任务号后沿用 `accepted` 和 `fetching`。历史回执、旧版 `translate`、挂载失败和重新翻译授权均按有风险处理。
- 行级重试创建新行 ID，复用当前检索批次的来源配置，追加到待查列表末尾。结果只有在该次进程成功退出且后台解析完成后才可选。取消或旧 ID 的回调不能覆盖新结果。

## v1.25 批量查找与任务修复

- 保留协议 1 和原 SQLite 数据格式。批量页每行发一次 `lookup`，来源为 `auto`。每个子进程最多等待 90 秒，批量页同时最多两个进程。单个进程可并行访问多个索引。`paper_preview` 只更新文字，收到 `papers` 且进程正常退出才提供可选项。
- 每批输入最多 128 KiB，每行最多 2,048 字节，去重后最多 50 条格式有效的输入。空行跳过。无效行另计，前 50 条逐行展示，超出部分合并为一条提示。DOI 和 arXiv 直达链接归一化，保留修订号。其他网址规范化协议与域名、移除片段。混合输入的无效行不发给 Worker。仅供题录的来源及已知撤回版本不得入队。
- `commitBulk` 按单行或勾选集合复核行 ID、候选 ID、服务器标识、分类和输出模式。其他行尚在查询时也可提交。锁定所选来源并跳过重复项，不改写已有任务。持久化成功后通过任务 ID 标记已入队，只清除已提交行的勾选。`retryNetwork` 以任务 ID 集合为参数，确认时再次检查资格，整批符合才写入等待状态。两种操作均不启动队列。
- 网络重试限于失败任务的准备和下载阶段，要求当前文库和分类可用、无本地文件依赖、无写入或翻译痕迹、未限流且来源允许下载。手动恢复沿用 `requireExistingItem`、`needsTranslationReview` 和 `translation`。上次重新翻译的许可不会自动继承到下次恢复。

## v1.24 候选文库查询与译文回传

- 独立短进程接收协议 1 的 `library_status`，请求包含 `zoteroURL`、`serverID` 和按界面顺序传入的 `papers`，最多 20 条，省略备选版本。仅查询本机 API v3 的父条目和附件元数据，不请求授权或附件正文。优先以 DOI 查询，其次为 arXiv 标识或题名。握手后查询预算为 6 秒，每次请求最多等待 2 秒，界面 9 秒后取消。检索中、批处理期间和无文库标识时不发起查询。
- 同名事件按输入顺序返回 `rows` 和 `serverID`。每行包含 `state`，仅唯一且版本可核对的条目返回 `key`。状态包括 `metadata`、`original`、`mono`、`dual`、`review`、`unmatched` 和 `unknown`。附件名称、类型、时间戳或摘要仅用作线索。显式指定来源时要求原文来源标识一致。遇到切库、截断或请求异常会放弃不可靠结果。查重与入库仍走原有核对流程。
- 队列翻译通过内部回调返回 `StagedOutput`，保存路径与绑定文件名的 SHA-256。上传前校验常规文件、大小及校验值。独立服务存在本机输出时跳过对应的 HTTP 取回。外部服务保留 HTTP 路径。队列格式与翻译回执格式不变。
- PDF2zh 的 `nextRuntime.state` 对检查、启动和预热状态执行有界等待。允许 ready、external 和未提供该字段的旧协议，后两种在环境页提示未确认就绪。显式异常或未知状态阻断新提交。

## v1.23 恢复与状态

- 保持通信版本 1。分类和连接探测结果新增可选的 `access`。缺少文库标识返回 `readonly`，有标识时区分 `pending` 与 `cached`。批次中 `filed` 和 `original_saved` 可发送 `verified`，授权失败返回 `denied`。分类探测不主动写入。
- 首次握手要求 `Zotero-API-Version: 3`。后续请求附上已知的 `Zotero-Server-ID`。HTTP 412 先复核文库，同库保留原有分类与标签更新的有限重试。检查失败或切库时发送 `batch_paused` 并标记 `access=changed`。HTTP 428 提示检查必要请求头。
- 批次的 `file` 阶段状态事件也需确认落盘。条目键在创建返回后立即落盘。创建结果未确认时通过 `requireExistingItem` 禁止重试直接新建。翻译恢复使用可选的 `needsTranslationReview`，无可验证结果和本机回执时停止。明确重新翻译仍需用户确认。
- 环境检测通过 `ready` 和可选的 `warning` 区分阻断、警告及正常。依赖清单来自所选服务目录，运行时版本由各虚拟环境的独立进程读取。服务状态通过 `nextRuntime.state` 检查。旧服务如未上报引擎状态，会在环境检测中显示警告。
- `QueueBackup` 可读取无版本的旧导出及版本 1。限制 32 MiB、50,000 个任务。预览时校验文库、分类、条目键、输出模式和任务标识。忽略外部路径、端口、翻译回执和重提许可。未归档的本地文件标记 `requiresLocalPDF` 后须重新选择。仅在确认后通过 `QueueRepository.insertNew` 整批插入，主键冲突回滚。

## v1.22 队列操作

- Swift 的入队、立即处理、编辑、移除及清理均为异步入口。写入期间不再接受第二个用户队列变更。检索和批次中已发出的事件仍可返回。退出会等待当前写入结束，不启动新的立即处理任务。
- 提前入队以检索结束时相同标识的题录更新标签和来源。核对时发现相同出版 DOI 被标为预印本或已撤回的出版版，或目标 arXiv 修订版已撤回，任务停止。缺少最终证据、写入失败和重启均不能把未核验记录转为可执行。
- `QueueRepository.remove(_ ids: Set<UUID>)` 使用单次事务删除指定记录。数据库缺行、内容无法解码、编号不符或语句出错均回滚，提交后再清理相应的应用暂存文件。此变更不修改数据库结构、Worker 协议或 Zotero API。

## v1.21 检索与队列

- 仍使用版本 1。队列新增可选字段 `awaitingVerification`、`automaticSource` 和 `sourceOptions`。预览任务保存后等待最终结果核对。取消、冲突、重启或所选记录未出现在最终结果时停止执行。待核验记录不能生成 Worker 请求。
- App 仅为自动模式下的同 DOI 出版版发送 `publicationAlternatives`。空数组允许补查 OpenAlex 的公开出版版。手动选择不发送该字段。Worker 再次筛查来源、版本、撤回状态和 DOI，沿用一次获取的时间预算。候选中的 PDF 链接不保证下载权限或文件可用。
- 同一批次在一个 Zotero 连接中复用分类 ID 集合，最长 30 秒。分类缺失、文库 ID 变化、写入冲突或任务报错后刷新。附件列表和文件地址只在同一条任务的连续读取中复用，写入前清除，不缓存 PDF 字节。写入仍使用版本条件和文库 ID。
- 后台事件按顺序落盘，关键回执等待 SQLite 提交。进度显示最多每 80 毫秒更新一次，阶段变化及完成立即处理。清空队列后保留损坏记录和用户文库。

## v1.20 增量字段

- Paper 可携带 `publication_type`、`source_type` 和 `source_subtype`。前者用于 Zotero 类型映射，后两者记录来源依据。`edition=preprint` 不生成会议标签。
- `confirm_pdf` 可附加 `existingItem`、`hasPreview`、`allowNew`。核对弱关联时，除 `confirm` 和 `skip` 外，尚未归档原文的任务可回复 `new`。明确冲突不能通过此途径覆盖。
- `translation_checkpoint` 的 checkpoint 可附带配置摘要 `profile`。没有可恢复任务但需要核对已有译文时，事件发送空 checkpoint 和 `needsReview=true`。用户确认可能再次计费后，队列请求才带 `restartTranslation=true`。下一次持久化翻译检查点会清除该标记。
- 仅有心跳或没有有效进展时，事件监听会切换到已有任务的只读查询。引擎数据缺失时采用服务进度，重复帧持续 5 秒且有服务百分比时降级。百分比表示当前阶段，队列完成以附件写入成功和结果确认为准。

## Swift ↔ Python Worker

v1.22 的请求和事件都带整数 `protocolVersion: 1`。未指定版本兼容旧版，未知显式版本拒绝执行。Swift 通过 WorkerMessage 解码事件类型，列表行按 Paper 和 Collection 分开解码。批处理消息不兼容时停止并显示结果未确认，禁止继续确认写入。


`WorkerProcess` 使用 `python -E -s -B -u worker.py` 启动进程，把单个 UTF-8 JSON 对象写入标准输入后关闭输入。Worker 在 stdout 逐行发出事件，供 `Workspace` 更新状态。批处理事件以 `jobID` 关联任务。

| `action` | 请求字段 | 主要返回 |
| --- | --- | --- |
| `collections` | `zoteroURL` | `collections`，包含 `rows: [{id, name}]`、`serverID` |
| `check_zotero` | `zoteroURL` | `zotero_connection`，包含 `count`，只读取分类 |
| `lookup` | `query`、`source`、`venue`、`year`、可选 `openalexKey` | 自动来源按完成顺序发送 `paper_preview`，最终 `papers` 包含 `rows`、`warning` |
| `import` | `paper`、`collection`、`mode`、`localPDF`、`serverID`、`zoteroURL`，以及可选 `localLabel`、`openalexKey` | 单篇过程与结果事件 |
| `batch` | `jobs`、`zoteroURL`，以及可选 `pausePath`、`controlDirectory`、`openalexKey`。每项包含 `jobID`、可选 `translation` 和入库所需字段 | 单篇过程与结果事件，最后发出 `batch_complete` 或 `batch_paused` |

`Paper` 的基础字段为 `title`、`authors`、`venue`、`year`、`doi`、`arxiv`、`url`、`pdfs`。额外来源字段为 `source`、`venue_source`、`conference_tag`。批处理还有 `zoteroKey` 和 `originalSaved`，用于回到原条目和复用原文。

- `edition` 取 `published`、`accepted`、`submitted`、`repository`、`arxiv` 或 `record`。`revision` 保存带 vN 的 arXiv 编号或尚未定版的基础编号。`withdrawn` 标记明确撤回。`versions` 仅用于展示，入队前移除，`pinned` 表示不得跨版本回退。所有新增字段可缺省，兼容旧任务。
- `paper_preview` 的 `rows` 是完整的当前快照，`message` 提示已返回的来源。界面按版本身份保留选择。明确撤回的记录不可保留勾选。
- `translation_checkpoint.mode` 保留初始提交模式，恢复允许只取所缺的输出。原文摘要、任务和文件名前缀需要一致。状态未知或明确失败时，恢复路径不发起新的翻译请求。
- `source` 的 Worker 值为 `auto`、`crossref`、`openalex`、`dblp`、`openreview`、`arxiv`。知网检索由 Swift 机构窗口承接。自动题名检索不请求 OpenReview，OpenReview 候选的 pdfs 为空，禁止入队。
- App 通过 `batch` 处理单篇与批量任务。设置 `controlDirectory` 后，`started`、`filed`、`original_saved`、`translation_checkpoint`、`complete`、`error` 带有唯一 `ack`。SQLite 保存后 App 在本批私有目录写入同名文件，内容为 `saved`。15 秒内未收到确认时 Worker 停止。
- `mode` 的值为 `none`、`mono`、`dual`、`both`。
- 可用来源成功完成检索但没有匹配项时，`papers.rows` 为空数组。自动模式下部分来源失败时，`warning` 记录这些来源的错误。所有检索来源都失败时，Worker 发出 `error`。
- Swift 通过创建本次批处理的临时 `pausePath` 请求在当前篇之后暂停。取消通过终止 Worker 进程发起。已存入 Zotero 的阶段由已有条目键和附件校验支持重试。
- 翻译请求可带 `pdf2zhDirectory` 和临时 `pdf2zhUpdateResponse`。收到更新事件后，Swift 将用户选择以 `update` 或 `skip` 写入该临时路径。

| 事件 | 业务字段与用途 |
| --- | --- |
| `started`、`status` | `message`、`phase`、可选 `progress`，更新状态和百分比 |
| `filed` | `key`、`tag`，记录 Zotero 条目和会议标签 |
| `confirm_pdf` | `token`、`title`、`doi`。预览同目录的 `{token}.pdf`，以 `confirm` 或 `skip` 回复，最长等待 15 分钟 |
| `translation_checkpoint` | `checkpoint` 记录 `taskId`、`port`、`stem`、`outputDir`、`mode`、`digest`、`state`，译文挂载后可传显式空值。缺少字段拒绝确认 |
| `pdf_source` | `url`、`label`，记录取得的 PDF 来源 |
| `ieee_direct_issue` | `detail`，记录 IEEE 直连失败原因。新直连开始时可发空值清除旧信息 |
| `original_saved` | 标记原文附件已入库 |
| `diagnostic` | `path`，供界面打开当前任务的翻译诊断 |
| `pdf2zh_update_available` | `currentVersion`、`latestVersion`，启动新 Server 前等待用户选择 |
| `complete` | `outcome` 取 `done`、`missing` 或 `failed`，可带 `reason`、`phase`、`url`、`message` |
| `error`、`cancelled` | 失败或中断信息 |
| `batch_complete`、`batch_paused` | 整批完成或在两篇之间暂停 |

```json
{"event":"status","jobID":"00000000-0000-0000-0000-000000000001","phase":"download","progress":50,"message":"正在下载 PDF"}
```

## 外部服务

| 服务 | 当前接口或入口 | 用途 |
| --- | --- | --- |
| Crossref | `GET https://api.crossref.org/works`、`/works/{doi}` | 题名排序、DOI 精确题录和出版链接。 [Crossref REST API](https://www.crossref.org/documentation/retrieve-metadata/rest-api/) |
| OpenAlex | `GET https://api.openalex.org/works`、`/works/https://doi.org/{doi}` | 题录与开放全文位置。可选密钥随请求发送。 [OpenAlex Works](https://help.openalex.org/data/works/) |
| DBLP | `GET https://sparql.dblp.org/sparql` | 计算机领域题录、出版地点与年份。 [DBLP SPARQL](https://blog.dblp.org/2024/09/09/introducing-our-public-sparql-query-service/) |
| OpenReview | `https://api2.openreview.net/notes/search`、`/notes?id=…` | 只读题录。请求仅限元数据接口，屏蔽 PDF 及附件下载，按论坛 ID 隔离记录。[OpenReview API v2](https://docs.openreview.net/reference/api-v2/openapi-definition) |
| arXiv | `https://export.arxiv.org/api/query`、`https://arxiv.org/abs/{id}` 和 `/pdf/{id}` | 预印本解析、题录和开放 PDF。 [arXiv API](https://info.arxiv.org/help/api/user-manual.html) |
| ACM / CVF | ACM 的 DOI 公开 PDF 入口与出版页、CVF 官方会议录和论文页 | ACM 直连失败后核对开放索引，必要时在同一队列任务中打开 ACM 网页。 |
| 知网 / IEEE | 站点论文页、当前校园 IP 或学校机构入口 | 知网从官方网页读取当前搜索结果，回传最多 20 条。出现验证时由用户在应用内完成。IEEE 支持含 `{url}` 或 `{articleNumber}` 的学校直达模板。 [OCLC EZproxy 直达链接](https://help.oclc.org/Library_Management/EZproxy/EZproxy_configuration/Starting_point_URLs_and_config_txt) · [Apple WebKit 数据存储](https://developer.apple.com/documentation/webkit/wkwebsitedatastore) |

### Zotero 本地接口

默认地址为 `http://127.0.0.1:23119`。读取文库服务 ID 并绑定队列目标。首次写入通过官方本地授权接口触发 Zotero 确认弹窗。 [Zotero Local API](https://www.zotero.org/support/dev/web_api/v3/local_api)

| 路径 | 用途 |
| --- | --- |
| `GET /api/` | 验证服务并读取 `Zotero-Server-ID` |
| `GET /api/users/0/collections` | 获取分类和父子结构 |
| `GET /api/users/0/items/top`、`GET /api/users/0/items/{key}`、`GET /api/users/0/items/{key}/children` | 查询已有题录和附件 |
| `POST /api/local/authorize` | 申请本机写入密钥 |
| `POST /api/users/0/items`、`PATCH /api/users/0/items/{key}` | 创建或更新题录及附件条目 |
| `GET /api/users/0/items/{key}/file/view/url` | 获取本机附件路径以复用原文 |
| `POST /api/users/0/items/{key}/file` 和本机上传 URL | 申请上传、发送附件字节和确认挂载 |

### PDF2zh 本地接口

Worker 使用 App 内置的对应架构 Python。翻译任务通过 `pdf2zhDirectory` 使用用户选择或自动识别的目录。`check_pdf2zh` 检查配置和运行环境，并返回 `pdf2zh_environment` 事件。翻译时 Worker 复用匹配的服务，或使用所选安装内的 `.venv/bin/python` 启动临时实例。配置读取 `config/config.toml`，翻译引擎为 `pdf2zh_next`，默认 `en → zh-CN`，双语布局为 `LR`。应用通过 PDF2zh 调用 DeepSeek。

| 路径 | 用途 |
| --- | --- |
| `GET /health` | 检查服务状态和输出目录 |
| `POST /translate` | 固定 Content-Length 的 JSON，按 192 KiB 分段生成同一个完整 Base64 字段，保留异步标记、引擎、语言及单双语输出选项 |
| `GET /events` | 接收与 PDF2zh 网页同步的任务进度，按 `taskId` 匹配当前论文 |
| `GET /api/tasks`、`GET /api/history` | 推送不可用时读取任务快照，从历史中补取完成结果 |
| `GET /api/task/{taskId}/log` | 复用既有服务时，从指定任务的终端日志尝试读取引擎总体进度和子阶段计数，必要时使用任务快照 |
| `GET /translatedFile/{filename}` | 拉取并验证译文 PDF，再挂载到原 Zotero 条目 |

由 App 启动的服务在临时目录中按任务接收 BabelDOC 结构化进度。引擎完成后，队列继续显示生成文件和入库阶段，直到附件保存完成。

## 本地数据与边界

| 数据 | 位置与使用方式 |
| --- | --- |
| 队列 | `~/Library/Application Support/Paper Inbox/queue.sqlite3`。单表 `jobs` 以任务 ID 存储 Codable JSON。用 `queue.lock` 防止两个进程同时写队列。 |
| 状态值 | `waiting`、`running`、`needsFullText`、`done`、`failed`、`interrupted`。重新认证以 `needsFullText` 配合 `reason=authentication` 表示。流程阶段为 `prepare`、`download`、`file`、`attach_original`、`translate`、`attach_translation`。 |
| 应用设置 | UserDefaults 存外观、检索来源、机构 URL、IEEE 直达模板、Zotero 地址和上次分类。 |
| 凭据 | OpenAlex Key 存 macOS 钥匙串。Zotero 用户选择长期授权时，密钥保存为应用支持目录内权限受限的文件。学校认证由 WebKit 站点会话管理。 |
| 临时 PDF 与诊断 | 机构原文挂载后清理下载暂存。PDF2zh 结束后清理当前提交生成的临时文件。译文缓存用于恢复挂载，挂载成功后删除。 |

队列运行时在界面刷新进度，阶段变化和处理结果写入 SQLite。选择「本篇后暂停」会处理完当前论文，选择「立即停止队列」会中断当前任务并保留任务记录。空闲时可清空可解码的任务和对应的应用暂存。导出 JSON 备份包含 `jobs` 与 `unreadable`，异常记录包含原始 ID、诊断信息与 Base64 数据。恢复时保留本机已有记录，跳过备份中的隔离行。

## 请求限制

| 路径 | 边界 |
| --- | --- |
| 公开题录与全文 | HTTP 80 或 HTTPS 443。不得包含用户凭据。每跳核对 IPv4 及 IPv6 结果，拒绝混入非公网地址、HTTPS 降级和循环。最多 5 次跳转，令牌仅用于首次 OpenAlex 请求。单 PDF 上限 100 MiB，每篇公开获取共享 90 秒网络预算。 |
| 机构会话 | 用户配置的 HTTPS 入口，允许安全页面产生的 blob。机构文件上限 100 MiB，监测声明、实时进度及文件大小，30 秒无进展或总时长 180 秒则停止。下载最多跳转 5 次。登录等待与文件传输分别计时。 |
| Zotero | 本机固定端点，禁止跟随跳转。单次响应 16 MiB，单页最多 100 条，重复键或达到 50000 条时停止继续翻页，分页间检查 60 秒时限。 |
| PDF2zh | 本机服务禁止跳转，事件流中断后轮询，连续失败使用有限退避。中断恢复时只读取已核对任务或配置目录下符合前缀的译文。 |
