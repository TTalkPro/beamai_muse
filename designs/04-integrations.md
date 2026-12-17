# 04 集成（muse_core 安全部分 + muse_integ）

规格见 I§3–§10。本文只记录 Erlang 实现上的决定。

## 1. 认证与签名（muse_core）

| 模块 | 内容 |
|---|---|
| `muse_auth` | `session(AccessKey)`：sample 模式不校验，live 模式先对两边做 SHA-256，再用 `crypto:hash_equals` 比较。生成 32 字节随机 token，存储时只存 `sha256hex(token)`，kind 为 `system/sessions`，24 小时过期。`owner(BearerOrCookieToken)` 从 token 查出 owner。`revoke(Token)` 用于登出 |
| `muse_signing` | 签名 key 文件见 I§3.2：44 字符的 base64 文本**原样**作为 HMAC key，文件权限 0600，先写 tmp 再 `file:make_link` 原子发布。`sign(Owner, Path) -> Url` 生成 `?owner=&expires=&signature=`，15 分钟过期。`verify(Req)` 用常数时间比较，签名绑定路径 |
| `muse_vault` | AES-256-GCM（`crypto:crypto_one_time_aead/7`），nonce 12 字节，AAD 为 `openmuse:credential:v1`，密文串为 `v1.<nonce>.<tag>.<ciphertext>`，三段都是无填充的 base64url。key 必须是标准 base64（带填充）且恰好 32 字节。规范化往返校验和各项错误文案逐条对齐 I§10 |
| `muse_rate_limit` | 固定窗口：每个 key 60 秒内最多 120 次，ETS 最多 10000 个 key；key 规则见 I§2.4。登录限流**改为按 IP**（每分钟 30 次），修正原项目的全局计数缺陷（08 分析里提到），这是有意的差异 |
| `muse_config` | 读取环境变量和可选的 `.env` 文件（不覆盖已有的环境变量，提示文案对齐 I§1.1），按原顺序校验，错误文案逐字对齐 |

UI 登录使用 HttpOnly cookie `muse_session`（值为同一种 token，`SameSite=Lax`，配置了 https 的 PUBLIC_API_URL 时加 `Secure`）。JSON API 使用 Bearer。两种方式共用 sessions 记录。

## 2. 文件与 PDF（`muse_files` + `muse_pdf`）

- `muse_files` 按 I§5.1–§5.4 实现（PDF 字节放在 bitcask `blobs` 的 `pdf/<id>` 下，幂等写入流程见 01-store §3）：
  - 存储布局、确定性 id（`deterministicFileId` 的位运算）、`sanitizeFileName`、keyed 写入时先写 tmp 再 link 的幂等逻辑；
  - 填表后的命名规则：去掉 `.pdf`，加上 ` — filled.pdf`；
  - `key'` 的 JSON 规则。
- `muse_pdf` 是端口客户端，背后是 `sidecars/pdf/index.mjs`（Node + pdf-lib，把原 `packages/integrations/src/pdf.ts` 移植成 JS，或用 tsx 直接运行）：
  - 协议：`{packet,4}` 帧，内容为 JSON：`{"op":"inspect"|"fill"|"sample","pdf":base64,"values":{...}}`，返回 `{"ok":...}` 或 `{"error":"PdfError","message":...}`；
  - 端口池大小为 2，单次调用超时 20 秒，超时后杀掉端口进程并重启；
  - 大小上限（10 MiB）和 `%PDF-` 头检查在 Erlang 侧先做一遍；
  - 示例 PDF 用 sidecar 生成一次，写入 `apps/muse_integ/priv/sample-permission-slip.pdf`，运行时不依赖 sidecar 生成。
- PdfError 统一映射为 HTTP 422。

### 2.1 任意文件与文件夹（M9-6，OpenMuse 只存 PDF）

- **两条写入路径**：`import/4,6` 仍是 PDF 专用（智能体工具、电脑导出、浏览器下载、填表、sample），不是 PDF 就 422，行为与 OpenMuse 一致；`upload/4` 收任意文件（`POST /api/files`、界面 `/upload`），单个不超过 `FILES_MAX_MB`（默认 25，最大 1024）。PDF 走原来的检查（≤10 MiB、≤500 页、sidecar 检查字段）。
- **类型判断**（`detect_mime/3`）：先看文件头（PDF、PNG、JPEG、GIF、WebP、BMP、WAV、MP3、FLAC、Ogg、MP4/M4A/MOV/AVIF、WebM、zip、gzip、7z、rar），扩展名只在媒体容器和 zip 系格式（`.m4a`、`.mkv`、`.docx`…）上细化文件头的结果；没有文件头再看扩展名，再看上传方声明的类型，都没有时按前 8 KB 是否为 UTF-8 文本定 `text/plain` 或 `application/octet-stream`。名字或声明是 PDF、内容却不是的，422 “This file is not a valid PDF”。
- **记录**：仍是 `files` 种类、Artifact 形状，新增 `kind`（`pdf | image | audio | video | text | archive | other`，由 MIME 推出）、`folderId`（`null` 为根目录）、`starred`、`updatedAt`（重命名、移动时更新，加星不算）。PDF 保留 `pageCount`、`fields`、填表副本的 `parentId`（副本放在源文件所在的文件夹）；其他文件没有 fields。M9-6 之前的记录没有这些键，`normalize/1` 读成根目录、`pdf`、未加星，不做迁移。
- **字节**：PDF 仍在 `blobs` 的 `pdf/<id>`，其他文件在 `file/<id>`。这样旧记录和旧 blob 不用动，维护时也能按前缀分开。删除文件时先删记录再删 blob（中途崩溃只会留下孤儿 blob）。
- **需要 PDF 的地方**用 `get_pdf/2`、`pdf_bytes/2`：`fill`、任务模型的 `inspect_pdf`/`fill_pdf`、document 任务的起点、电脑的 `import_pdf`（`POST /api/computer/files/import`）。对非 PDF 返回 422 ““名字” is not a PDF. Only PDFs can be inspected, filled or copied to a computer.”。电脑的 `export_pdf` 和浏览器下载导入仍走 `import`，只收 PDF。浏览器下载对应的文件被删除后再导入，会重新下载而不是报 404。
- **文件夹**：`file-folders` 种类，`{id, name, parentId, createdAt}`，可任意嵌套（没有移动文件夹，所以不会成环）。名字去首尾空白，1–80 字符，不能含 `/`、`\` 和控制字符，同一父目录下不区分大小写不能重名（409）。删除默认要求为空（409 “The folder is not empty”），`recursive` 时连同子文件夹和其中的文件一起删除。`folder_path/2` 给面包屑用。
- **内容路由**（`GET /api/files/:id/content[?download=1]`，`serve/2`）：`content-type` 用文件自己的类型；PDF、常见位图（PNG、JPEG、GIF、WebP、AVIF、BMP、ICO）、音频、视频默认 `inline`，其余和 `download=1` 一律 `attachment`；`text/html`、XHTML、SVG、XML、JavaScript 从不 inline，一律以 `application/octet-stream` 附件发送；始终带 `x-content-type-options: nosniff`。
- **请求大小**：`muse_mw` 对 `POST /upload` 和 `POST /api/files` 放宽到 `max(FILES_MAX_MB + 1 MiB, 12 MiB)`，multipart 读取上限为 `FILES_MAX_MB + 64 KiB`，精确上限由 `muse_files` 检查（413 “Files must be N MB or smaller”）；其他路由仍是 12 MiB。
- **JSON API**（按原有风格，尽量小）：`GET /api/files[?folder=<id>|root]` 返回 `{"files": [...]}`（签名 URL，带 `folderId`）；`POST /api/files` 收任意类型，文件夹用 multipart 字段 `folder` 或 `?folder=`；`PATCH /api/files/:id` `{name?, folderId?, starred?}`；`DELETE /api/files/:id`；`GET|POST /api/file-folders`（`{name, parentId?}`）、`PATCH /api/file-folders/:id`（`{name}`）、`DELETE /api/file-folders/:id[?recursive=true]`（返回删除的文件数和文件夹数）。`GET /api/workspace` 的 `files` 也带上新字段，PDF 的形状不变。

## 3. Docker 电脑（`muse_computer*`）

- 镜像直接复用原 `apps/computer`（拷贝到 `computer/`）：`docker build -t openmuse-computer:local computer`。
- `muse_docker`：
  - 通过 `open_port({spawn_executable, Docker}, [{args, Argv}, {env, 白名单环境}, exit_status, binary, stderr_to_stdout?])` 调用 docker，**不经过 shell**；
  - stdout 和 stderr 要分开采集。docker exec 本身无法分离这两路，这里用 `/bin/sh -c 'exec 2>&3'` 之类的技巧**不可取**。正确做法是把 stderr 重定向到端口程序 `muse_run`：一个极小的 C 或 Python 包装器，或者用 `erlexec`。决定用 **erlexec**（hex `erlexec`），它支持分离 stdout/stderr、杀进程组和超时；
  - argv 逐字对齐 I§6.4（create、start、exec、stop、文件操作）。
- `muse_computer`（对应 computer.ts）：
  - lease 记录 `computer-state/lease`（180 秒，原项目不续租，这里照搬）；
  - 执行前先写一条 `running` 状态的 receipt，执行后更新；
  - 幂等键（operation id 重放时返回原结果）；
  - 输出截断上限见 I§6.1；
  - 宿主侧 35 秒兜底超时；
  - docker 客户端断开时直接 stop 容器。
- `muse_computer_files`：`docker exec -i ... python3 -I /opt/openmuse/files.py`，请求通过 stdin 传 JSON，超时 8 秒。
- `muse_computer_tools`：工具定义按 E§8.1 逐字实现，scope 区分 chat 和 task。
- E2B 桌面：不支持（用户决定，2026-10-23）。`muse_computer_provider` behaviour 保留，目前只有 Docker 一个实现。
- Docker 桌面版（`COMPUTER_DESKTOP=true`，新增）：镜像 `computer/Dockerfile.desktop`（Xvfb + openbox + xterm/LibreOffice/mupdf）。`muse_docker:create_args/3` 的 `desktop` 变体保持同样的隔离，放宽限额（1536m、512 pids、2 CPU、256 MiB /tmp），入口改为 `/opt/openmuse/desktop-init`，加 `DISPLAY=:0` 和标签 `dev.openmuse.variant=desktop`；`light` 变体的 argv 与原来逐字相同。附着时按配置的变体核对，另一变体的容器拒绝附着。
- `muse_computer_desktop`：桌面动作（截图、点击、键入、按键、滚动、等待），schema 与文案照搬 OpenMuse 的 E2B 桌面；通过 `docker exec` 运行固定脚本，xdotool 参数作为位置参数传入（不拼接 shell 字符串）；先释放修饰键，输入失败 exit 3，截图失败 exit 4；receipt、截图存储和幂等重放同 OpenMuse。

### 3.1 电脑池（新增，2026-10-25；OpenMuse 每个用户只有一台电脑）

- **一个 scope 一台电脑**：对话 `thread:<threadId>`、后台任务 `task:<taskId>`。对话委派的任务记下对话（任务的 `threadId`，`muse_agent_service:create_task/5`）并用对话的电脑，所以一个对话和它的任务只有一台电脑；API 和目标计划建的任务、或对话已删除的任务用自己的 `task:<taskId>`（`muse_task_model:computer_scope/2`）。没有默认电脑（2026-10-26 去掉）：旧版本按用户建的那台（scope `user`）作为“旧的默认电脑”保留，不再新建。电脑 id = `sha256hex("computer:" ++ owner ++ 0 ++ scope)` 的前 16 位，同一 scope 永远找到同一台电脑，智能体不用记 id。
  - 聊天在 `muse_chat_agent` 里传 `thread:<threadId>` 作电脑 scope、`chat:<requestKey>` 作 operationId 前缀（幂等键与 OpenMuse 相同）；任务传上面选出的电脑 scope 和 `task:<taskId>`（operationId 前缀）。对话和任务会同时用一台电脑，所以智能体工具（命令、文件、use_desktop）遇到 409 Computer is busy 时每秒重试，最多 `computer_busy_wait_ms`（muse_agent 环境，默认 180 秒，等于 lease 时长）；被拒时什么都没执行，命令的幂等键不变，所以重试安全。`/api/computer/*` 仍立即返回 409。`muse_computer_tools:tools/3` 仍可用，从 `chat:<threadId>:<msgId>` 推出 thread。
- **ref**：`muse_computer` 的所有函数接受 `ref()` = `{Owner, Id}`，不再接受只给 owner。旧的默认电脑（`is_legacy/1`）保留 OpenMuse 的名字（容器 `openmuse-<dep>-<ownerhash>-computer`、卷 `...-workspace`、lease `computer-state/lease`、receipt 不带 `computerId`）；其他电脑：容器/卷名加 `-<id>`，标签加 `dev.openmuse.computer=<id>`（创建时再加 `dev.openmuse.scope=<scope>`），lease `computer-state/lease:<id>`，receipt（命令和桌面动作）带 `computerId`，最新截图 `computer-desktop-screens/latest:<id>`，文件 `<sha256hex(owner)>-<id>.jpg`，签名截图 URL 一律加 `&computer=<id>`（旧的默认电脑也加）。附着时的隔离核对（标签、挂载、网络、用户、环境变量白名单、限额）按容器逐个进行。
- **注册表** `muse_computers`：记录 `computers/<id>`（每个 owner）：`id, scope, title, container, volume, variant, status (running|stopped|error), createdAt, lastUsedAt, startedAt`。命令、文件操作、桌面动作、启动都会刷新 `lastUsedAt`。列表时标题实时取对话/任务的 `title`，取不到用存的标题。
- **自动启动**：工具第一次执行命令（`execute/3` 的 `auto_start`）、文件操作（`ensure_running/1`）或桌面动作（`desktop_action/3` 的 `auto_start`）时，电脑没运行就先启动；`start_computer` 仍保留但可选。`/api/computer/*` 不自动启动（OpenMuse 的 409 不变），且必须指定电脑：`?computer=<id>`（当前用户的电脑，否则 404）或 `?thread=<threadId>`（该对话的电脑，没有就建记录；对话不存在 404）；都不给是 400。
- **`muse_computer_pool`**（muse_integ 下的 gen_server，60 秒一次）：
  - 准入：启动一台停止的电脑时，若本部署（按 `dev.openmuse.deployment` 标签 `docker container ls`）已有 `COMPUTER_MAX_RUNNING`（默认 4）台在运行，先停最久未用的空闲电脑（`stop_if_idle/1`：拿得到 lease 才停，正在执行命令的不停）；都在忙则返回 503 `All N running computers are busy (COMPUTER_MAX_RUNNING). ...`。准入用 `global:trans` 按部署串行，避免并发启动挤爆上限。
  - 空闲停止：运行中且 `COMPUTER_IDLE_MINUTES`（默认 15）分钟未用的电脑停止，卷保留。
  - 保留期：停止且 `COMPUTER_RETENTION_DAYS`（默认 7）天未用的对话/任务电脑整台删除（容器 + 卷 + receipt + lease + 截图 + 记录）。旧的默认电脑不自动删：卷里可能有池之前留下的唯一一份文件，用户下载后自己删。
  - 对账：每次巡检按 Docker 修正记录的 `status`（记录说 running 但容器没了或停了 → stopped）。启动时还处理无记录的容器（`docker ps -a` 按部署标签）：能从标签恢复 owner（在 store 里已知的 owner 中按 owner 哈希匹配）和 scope（`dev.openmuse.scope`，默认电脑没有电脑标签即 `user`）且 id 一致的，收编为已停止的电脑；恢复不了的停止并保留，写警告日志。**不自动删除**：卷里可能有唯一一份文件。
  - `overview/0`：运行中的容器名、上限、空闲分钟和 `docker stats --no-stream`（缓存 5 秒），供管理页使用。
  - 测试环境设 `muse_integ` 的 `computer_pool_timer = false` 关掉定时巡检。
- **镜像更新自动重建**（2026-10-26）：启动一台停着的电脑时，`docker image inspect` 取当前镜像的 id，与容器 inspect 里的 `Image` id 比较；不同（`make computer-image` 之后）就只删容器、在同一个 `/workspace` 卷上按新镜像重建再启动，记一条 notice 日志。运行中的电脑不动，下次停后再启动时更新。任一 id 取不到就照旧启动旧容器（`muse_computer_docker:outdated/1`）。
- **删除** `muse_computer:delete/1`：正在执行命令则先 Stop，然后按名字 `docker container rm --force` 和 `docker volume rm`（不做附着核对，所以配置变更后被拒绝附着的容器也能删掉重建）。
- **网络** `COMPUTER_NETWORK`：`bridge`（默认，能上网，也能访问宿主机所在局域网）或 `none`（OpenMuse）。`muse_docker:create_args/4` 只改 `--network` 的值；附着时要求容器恰好在所配置的网络上（`NetworkMode` 和 `Networks` 的唯一键），另一设置下创建的容器以专门文案拒绝。快照 `network` 为 `enabled`/`disabled`；智能体说明 `none` 用 OpenMuse 原文，`bridge` 用联网版本（没有浏览器、没有凭据；镜像无 curl、无系统 CA 证书）。
- **界面**：`/computer` 是电脑列表（名称、状态、类型、最近使用、CPU/内存、打开/启停/删除），`/computer/<id>` 是单台电脑页，只用来查看和管理（见 05-web-ui.md）。动作带 `#{id => Id}`，每次都核对电脑属于当前用户。
- **文件传输**（新增）：`files.py` 增加 `read_file`/`write_file`（任意普通文件 ≤10 MB，base64，拒绝符号链接），`muse_computer:download/2`、`upload/3`；`GET /computer-files/<id>/download?path=` 以附件下载，`POST /computer-files/<id>/upload?dir=` 收 multipart 的 `file` 部分写进该目录（同名覆盖）。两者走会话 cookie（muse_ui_computer_files），不是 JSON API。
- **回答产物的扫描**（新增，M9-11）：`files.py` 增加 `changed_since`（请求 `{operation, path: "/workspace", since, limit, maxBytes, depth}`，`since` 是 epoch 毫秒），从 `/workspace` 逐级用 `O_NOFOLLOW` 打开目录往下走，返回 mtime ≥ `since` 的普通文件 `{path, size, mtime}`（按路径排序），超过 `maxBytes` 的放进 `skipped`（`reason: too_large`，最多 50 条），超过 `limit` 个文件或走过 20000 个目录项时 `truncated: true`。跳过：符号链接（不跟随也不列出）、以 `.` 开头的文件和目录（含 `.venv`、`.cache`、`.openmuse-*` 临时文件）、`node_modules`、`__pycache__`、`venv`、`site-packages` 目录、`*.pyc`/`*.pyo`。Erlang 侧是 `muse_computer:changed_since/3`（默认 50 个、8 层、10 MB），是文件操作而不是 `run_computer_command`，所以不产生命令 receipt；电脑没在运行就失败，不会因此启动电脑。纯 Python 的单元测试在 `computer/tests/test_files.py`（eunit 的 `muse_files_py_tests` 调它），真实容器里的行为在 `muse_computer_SUITE` 的 Docker 组（`changed_since`）。镜像要重建才有这个操作；旧镜像返回失败，产物只是收集不到。

### 3.2 桌面操作优化（M14，2026-12-16；借鉴 freefall，OpenMuse 没有）

参照 walidboulanouar/freefall（MIT，macOS 语音 + 屏幕 agent）的四个做法，按 muse 的 Docker 桌面改写。目标是更少的模型往返、更少的截图 token，以及更准的点击位置。

- **无障碍树（`inspect` + `element`）**：桌面镜像加 `at-spi2-core`、`python3-pyatspi`、`libreoffice-gtk3`。`desktop-init` 用 `dbus-run-session -- /usr/libexec/at-spi-bus-launcher --launch-immediately` 启动 a11y 总线：总线地址写在 X 根窗口的 `AT_SPI_BUS` 属性上，GTK 应用和辅助脚本都从这里找到它，所以不需要会话总线，也不需要新增容器环境变量（附着时会核对环境变量白名单）。`desktop-init` 和 `gui` 设置 `SAL_USE_VCLPLUGIN=gtk3 GNOME_ACCESSIBILITY=1`，让 LibreOffice 用 GTK3 插件并打开无障碍；openbox 菜单启动的程序继承 `desktop-init` 的环境。
  - `/opt/openmuse/a11y.py list` 遍历所有显示中的顶层窗口，活动窗口排在最前，收集可交互角色（button、menu、menu item、check box、combo box、text、page tab、document text 等）以及有名字的 dialog/alert。限额：150 个元素、4000 个节点、8 秒；`MANAGES_DESCENDANTS` 的子树（Calc 单元格、长列表）不展开。名字缺省时取 description，因为工具栏按钮通常只有提示文字。可编辑字段带前 80 个字符；password text 永远不读。LibreOffice 的隐藏菜单栏会重复出现，同名 menu 只保留一个。
  - **坐标校正**：LibreOffice 的 GTK3 root pane 报的屏幕坐标偏上了菜单栏的高度（25 px），它的整棵子树都跟着偏。规则是：子节点与父节点尺寸相同、位置不同且不在父节点内，就把它贴回父节点，并把这个偏移传给它的所有后代。`verify` 沿路径重算同样的校正。实测工具栏按钮的中心与截图一致。
  - `inspect` 的结果只有文字，不发图：每个元素一行，`#N role "name" at (cx, cy) WxH [states] = "text"`，`at` 是中心点。元素（n、path、role、name）存在 `computer-desktop-elements/latest[:<id>]`，下一次 inspect 时覆盖。
  - 动作可以用 `element: N` 代替 `coordinate`（left/double/triple/right/middle_click、mouse_move、scroll、type）。发送输入前先用 `a11y.py verify PATH` 重读这个元素：role 和 name 都没变才点它现在的中心，否则返回 409，要求重新 inspect，不发任何输入。`type` 带坐标或元素时，先点一下让它获得焦点，再打字。
  - 元素名字和文字都是不可信的屏幕内容：工具结果里附带说明，智能体说明里也写明。
- **等画面稳定再截图**：OpenMuse 输入后固定等 1 秒。现在是先等 0.15 秒，然后每 0.15 秒截一张质量 10、不带指针的探测图，用 `cksum` 比较，连续两张相同就截正式图；最多 12 张探测，约 2.5 秒封顶，探测失败就直接截。实测 xterm 约 0.33 秒。
- **画面没变不再发图**（`skip_unchanged`，只有智能体工具开启）：截图记录多存一个 `sha256`。输入后的截图与最新一张字节相同时，不发图、也不存，结果写 `unchanged: <receiptId>`，receipt 的 stdout 是 `Screen unchanged since receipt …`，`screenshotUrl` 指向仍然有效的那一张。显式的 `screenshot` 永远带图；HTTP API（`/api/computer/desktop/actions`）照旧。注意：闪烁的光标（LibreOffice）或 xterm 打字后指针重新出现，都算画面变化，这时照常发图。
- **一次调用多个动作**（`actions`）：1–10 个输入步骤（不能是 screenshot、zoom、inspect），顶层 `action` 和 `actions` 二选一。每步一次 `docker exec`，步骤之间做最多 5 张探测的稳定等待，最后只截一张图。整批共用一个 receipt 和一个幂等键，命令行是 `desktop step1; step2; …`。某步执行结果不确定时停止并标记 uncertain，后面的步骤不发；某步的元素对不上时也停止（第一步就对不上时返回 409，什么都没发）。
- **新动作**：`triple_click`、`middle_click`、`left_click_drag`（`start_coordinate` 到 `coordinate`，mousedown/up 之间各停 0.1 秒）、`left_mouse_down`、`left_mouse_up`、`zoom`。`zoom` 用 `region: [x0, y0, x1, y1]`（至少 4×4）截取一块区域，由 `/opt/openmuse/zoom.py`（python3-pil）按整数倍放大到不超过 1280×800、最多 4 倍；结果带 `zoom: {region, factor}` 和换算说明，不当作最新截图保存，所以没有 `screenshotUrl`。
- **修复（顺带发现）**：xdotool 的 `mousemove --sync` 移到指针已经在的位置时，会一直等一个不会到来的移动事件，卡 15 秒（真实容器里复现）。这个问题照搬自 OpenMuse，同一处点两次就会触发，批量和按元素点击时更常见。现在改为 `mousemove X Y sleep 0.05`：XTest 事件本来就是按顺序处理的。
- 没有借鉴：语音、macOS 菜单栏、ScreenCaptureKit 连续帧流（muse 由模型主动请求截图）、本地 grounding 小模型、用小模型判断步骤是否完成。

## 4. 浏览器（`muse_browser` + `muse_browser_docker`，M9-16）

OpenMuse 用 Playwright worker（无头 Chromium，经 CDP 控制）；2026-10-26 换过一版 WebChat/CDP worker（仍是无头 Chromium + CDP）。两者在检测页上都会暴露（`navigator.webdriver`、`HeadlessChrome`、SwiftShader、CDP 痕迹），在知乎、CSDN、Medium、搜狗/微信、小红书上被拦（2026-10-26/27 原型对比，原型目录已删除）。现在是**每个用户一个有界面的浏览器容器**（M9-16 是 Google Chrome，M11 起换成 Debian 的 Chromium），完全不用 CDP，细节见 [docs/browser.md](../docs/browser.md)：

- **镜像** `browser/`（`make browser-image` → `muse-browser:local`）：Firefox ESR（apt 的 `firefox-esr` + `firefox-esr-l10n-zh-cn`，M13；M11 起是 Chromium、之前是 Chrome）+ Xvfb + openbox + xdotool，扩展由托管策略（`/etc/chromium/policies/managed`）强制安装，`browserd`、原生消息宿主、`egress.py` 出口代理。
- **通道**：`muse_browser_docker:call/3` 每个请求一次 `docker exec -i … ctl.py` → browserd 的 unix socket；扩展经原生消息连到 browserd。页面够不到任何一端，容器不发布端口。
- **会话**：每个会话一个浏览器窗口；登录态在用户的卷里共享。`muse_browser` 的导出函数和 `/api/browsers/*` 不变（`browsers`、`chat-browsers` 归属记录，revive 到最后的网址，签名预览和控制台，PDF 下载导入）。仍按会话串行化（`muse_browser_serial`）。
- **输入**：智能体的 click、drag（滑块）、text、key、scroll 都经 xdotool 发到该会话窗口，带拟人轨迹。人在控制台用实时画面（M10，§4.1）直接操作；整段文字（中文等）仍走 `input` 的 text（粘贴）。
- **生命周期**（`muse_browser_pool`）：第一次用到时启动，`BROWSER_IDLE_MINUTES`（默认 30）无活动就停，卷保留；镜像更新后停着的容器下次启动时重建。标签 `dev.openmuse.managed=browser-v1`，不进电脑池。
- **浏览器不加限制（M11-4）**：托管策略只剩 `ExtensionInstallForcelist`、`ProxySettings`、`DownloadDirectory`；开发者工具、其他扩展、密码管理、翻译、登录同步、`chrome://` 页面、WebRTC、QUIC/DNS 都是默认行为（原来的 `URLBlocklist`、`DeveloperToolsAvailability`、`WebRtcIPHandling`、`--disable-quic`、`--host-resolver-rules` 等都删了），详见 docs/browser.md“浏览器本身不加限制”。
- **出口与加固**：规则与原 worker 相同（只 http/https、80/443，解析后必须是公网地址），HTTP(S)/WebSocket 都经过代理；WebRTC 的 UDP 不经过代理（为了像普通浏览器）；只读根、`--cap-drop ALL`、no-new-privileges、`priv/browser-seccomp.json`、浏览器沙箱开启、资源限制。
- **配置**：`BROWSER_ENABLED`、`BROWSER_IMAGE`、`BROWSER_IDLE_MINUTES`、`BROWSER_NETWORK`；`BROWSER_WORKER_URL`、`WORKER_TOKEN`、`sidecars/webchat-browser`、`scripts/run-browser-worker.sh` 都删了。
- **测试**：`muse_fake_browser`（不需要 Docker）；真实浏览器的 `muse_browser_SUITE` 由 `MUSE_TEST_BROWSER=1` 打开（`MUSE_TEST_BROWSER_IMAGE` 选镜像，默认 `muse-browser:chrome-test`，没有才从 `browser/` 构建，所以改了镜像要传 `muse-browser:local` 或先删掉旧的 `chrome-test`）。
- **Chromium 的差异（M11）**：Debian 的 `/usr/bin/chromium` 包装脚本在没有 `--enable-remote-extensions` 时加 `--disable-background-networking` 和 `--disable-extensions-except`，策略强制安装就不会下载，所以 `init.sh` 传这个开关、镜像删掉 `/etc/chromium.d/extensions`（它还会加一个空的 `--load-extension=`）；保留 `/etc/chromium.d/apikeys`（否则窗口顶部有“缺少 Google API 密钥”提示条，画面和视口都会变）。界面语言要 `chromium-l10n`。X 窗口类是 `chromium`（browserd 按它找窗口）。扩展本身不用改：它用到的 API（tabs、scripting、webNavigation、downloads、nativeMessaging、captureVisibleTab）在 Chromium 里一样。版本与当时的 Chrome 相同（156.0.8078.47），用户卷里原有的 Chrome profile 直接沿用，登录态不丢。

### 4.3 换成 Firefox ESR（M13）

用户决定（2026-10-27）：同一台机器上全新 profile 的 Chrome/Chromium 打开微信公众号文章都被转到“环境异常”验证页（去掉代理、去掉启动参数、换显卡标识都一样），全新 profile 的 Firefox 直接显示正文，所以浏览器换成 Debian 13 的 `firefox-esr`（共享浏览器镜像和桌面电脑镜像都换）。细节见 docs/browser.md。

- **扩展**：同一份 `background.js`，经 `B = browser || chrome` 调 WebExtension API；manifest 改成 MV2 持久后台页（Firefox 里 MV2 不会被卸载，权限安装时即授予），固定 id `bridge@beamai-muse.invalid`。`page-markdown.js` 不变。Firefox 在新导航开始后会把上一页未完成的加载以主框架 `NS_BINDING_ABORTED` 报出来，导航等待里把“中止”当成可能的下载，不是就继续等新页面。
- **安装**：XPI 放在 Firefox 系统作用域（Debian 的构建在这里接受未签名扩展；放进 profile 会被 `ERROR_SIGNEDSTATE_REQUIRED` 拒绝），`extensions.autoDisableScopes=0`，策略 `Extensions.Locked`。原来的 CRX 打包和出口代理提供的 update.xml 不再使用。
- **策略/首选项**：`policies.json` 只有锁定扩展、代理、下载目录、中文界面；`prefs.js` 只跳过首次运行界面、崩溃不恢复、localhost 走代理。启动参数只有 `--profile`、`--no-remote`。
- **profile**：`$DATA/firefox`（共享容器 `/data/firefox`，桌面电脑 `/workspace/.muse-browser/firefox`），原来的 Chromium profile 原样留着不用，登录需要重新做一次。
- **沙箱**：Firefox 内容进程在自己的用户和网络命名空间里（PID 命名空间与父进程相同，这是 Firefox 的做法），`muse_browser_SUITE:hardening` 按此检查。

### 4.2 浏览器跑在对话的桌面电脑里（M12）

用户决定（2026-10-27）：对话或任务已经关联了桌面版电脑时，浏览器直接在这台电脑里运行，一个对话的工作集中在一个容器里。细节见 docs/browser.md“浏览器跑在哪个容器里”。

- **镜像**：`computer/Dockerfile.desktop` 用 BuildKit 命名上下文 `browser`（`make computer-desktop-image`）装进 browser/ 的整套浏览器，镜像标签 `dev.openmuse.browser=1`；openbox 规则让 Chromium 窗口无边框、贴左上角，其他程序不变。
- **启动**：不常驻。第一个请求 `ctl.py --embedded` 在锁下以 `setsid` 启动 `init.sh --embedded`（用桌面自己的 Xvfb/openbox，数据 `/workspace/.muse-browser`，下载 `/workspace/Downloads`，语言 zh-CN、时区上海只对浏览器进程生效），然后等 browserd 的 socket。
- **布局**：browserd `MUSE_BROWSER_LAYOUT=screen`，扩展 `ensure` 带 `layout`，窗口占满屏幕（1280×800），页面区域约 1271×707；共享容器仍是 `viewport`（页面正好 1280×800）。输入坐标按会话实际的页面区域校验，`show` 按实际屏幕裁剪。
- **路由**（`muse_browser_docker:call/3`）：带 `session` 的请求先求 `host/2`：会话的电脑范围（`muse_browser:scope_of/2`：创建时记下的 `task:`/`thread:`，否则它所属对话）有桌面电脑记录、`COMPUTER_DESKTOP` 开、`COMPUTER_NETWORK=bridge`、电脑能启动且容器带浏览器（`muse_computer_docker:browser_container/1`：镜像标签加 seccomp）时用电脑，否则用户的共享容器。`host` 变了就在旧容器（若在运行，`ctl.py --if-running`）关掉窗口；新容器里没有窗口，muse_browser 的 revive 按最后网址重开。电脑被使用时 `muse_computers:touch/2`，实时画面（`vnc_args/3`、`touch_session/2`）也跟着会话所在的容器。
- **电脑容器设置**：桌面版加 `seccomp=<browser-seccomp.json>`、`--shm-size 512m`，内存 2560m、pids 1024；附着检查接受旧的（只有 no-new-privileges）和新的（加上浏览器 seccomp）两种，旧容器在镜像重建后下次启动时重建。
- **测试**：`muse_computer_desktop_SUITE:browser_in_desktop`（真实 Docker，`MUSE_TEST_DOCKER=1`）：先在共享容器，电脑出现后搬进电脑（Chromium 在电脑里、页面区域、输入越界被拒、实时画面是电脑容器、共享容器里的窗口已关），电脑删除后搬回。

### 4.1 实时画面（VNC，M10；浏览器控制台和桌面电脑共用）

原来控制台是 2 秒一张截图，按下和松开两个点由 xdotool 事后补一条直线，看不到拖动过程，滑块验证容易失败，hover、滚轮、右键也做不了。现在两处都换成 VNC：

- **容器内**：镜像加装 `x11vnc`，但不常驻、不监听端口。每个观看者一次 `docker exec -i <容器> x11vnc -inetd -display :0 …`（`muse_docker:vnc_args/2`），RFB 走这次 exec 的 stdin/stdout（x11vnc 的 libvncserver 会对 stdin 做 `recv()` 探测，管道不行，所以先用一段 `python3 -c` 中继给它一个 socketpair）；连接断开时 stdin 收到 EOF，x11vnc 随之退出。`-nopw`（只有经过 muse 认证的连接能到达这里）、`-nosel`（不交换剪贴板）、`-viewonly`（只看时由 x11vnc 自己丢弃输入）、`-clip WxH+X+Y`（只显示一个矩形）。
- **浏览器**：`muse_browser:vnc/2` 先请 browserd `show` 把会话窗口提到最前并报告它在屏幕上的矩形（含浏览器工具栏，裁到 1440×900 内），再按这个矩形 `-clip`；会话没有窗口时照常先 revive。人的输入不经 browserd 的 `input_lock`：控制台是在智能体等人（`request_takeover`）时用的。同一用户的另一个会话被智能体操作时会把自己的窗口提到前面，画面会跟着变，这是已知限制。
- **桌面电脑**：`muse_computer_desktop:vnc/2` 显示整个 1280×800 屏幕，默认只看；`control` 时可操作。人的操作不占 lease、不写 receipt（不是智能体的动作）。容器仍然没有网络。
- **中转**：`muse_vnc_handler`（designs/05 §5.1）把 WebSocket 二进制帧和 exec 的 stdin/stdout 原样对接；`muse_docker:stream/1` 用 erlexec 起进程并与 handler 链接。
- **空闲**：打开着的浏览器画面算浏览器在用（每 30 秒 `muse_browser_docker:touch/1`，和原来截图轮询一样）；桌面只有在“操作桌面”时才算电脑在用（`muse_computers:touch/2`）。

## 5. Google（已删除）

M9-4（2026-10-26）按用户决定删掉了 Google OAuth、Gmail 和 Calendar（原 `muse_google_auth`、`muse_google_api`、`muse_google_ws`、`muse_gmail`、`muse_gcal`、`muse_mail_text`），连同 `GOOGLE_CLIENT_ID`/`GOOGLE_CLIENT_SECRET` 配置、`/api/google/*` 路由和 `/apps` 页面。以后会内置日程和邮件收发，作为新的工作重新设计；它们的外部写入通过审批的操作类型接入（02-engine §5）。`muse_vault` 和 `TOKEN_ENCRYPTION_KEY` 保留（live 模式仍然必填，与原项目配置兼容），内置邮件（§7）用它加密邮箱密码。

## 6. 工作区（`muse_workspace`）

- 快照（I§4.4）：mode、profile、files、browsers、actions、activity、connections（只剩 browser 和 openbot）、runtime；没有 `mail` 和 `events`，`?q=` 不再使用。
- `section_snapshot/2` 给任务模型的 `read_workspace`：只有 files（不带 URL）。
- sample 模式在第一次登录时（`ensure_sample/1`）把郊游同意书（`muse_pdf:sample/0`）放进“文件”，来源“Sample · Lincoln Middle School”。原来的示例邮件、日程和那条待审批的日程提案（`muse_workspace_seed`）都删掉了。
- 外部写入不再经过工作区：由注册的操作类型自己执行（02-engine §5）。

## 7. 邮件收发（`muse_mail_client` + `sidecars/mail`，M9-8）

内置邮件读写用户现有的邮箱：IMAP 收信，SMTP 发信。协议层是一个 Node 端口程序，引擎侧的账号、同步、发送和审批类型见 02-engine §9。

**为什么用 Node sidecar 而不是 Erlang**：邮件的难处在 MIME 和字符集（中文邮件大量是 GBK/GB2312、Big5，RFC 2047 编码的头，quoted-printable，嵌套的 multipart，只有 HTML 的邮件要转出文本）和 IMAP 客户端本身（literal、IDLE、CONDSTORE、各家服务器的怪癖）。imapflow、mailparser、nodemailer 是这几件事维护最积极的参考实现（同一作者，mailparser 用 iconv-lite 处理全部常见字符集）；OTP 只有 UTF-8/Latin-1，gen_smtp 只解决发信，IMAP 和字符集都得自己写。代价是多一个 Node 进程，而 PDF 辅助程序已经需要 Node。依赖钉死在 `sidecars/mail/package.json`（`--save-exact`）和 `package-lock.json`：imapflow 2.9.1、mailparser 3.12.4、nodemailer 10.2.1（共 46 个包，约 14 MB）；`make sidecars`、`scripts/deploy.sh`、`scripts/check.sh` 用 `npm ci` 安装（check.sh 只在缺 `node_modules` 时装，并跑 `npm test`）。

**协议**（`sidecars/mail/README.md`）：`{packet,4}` JSON 帧，请求带 `id`，回复可以乱序（慢的服务器不挡别的账号）。操作：`verify`（IMAP 和 SMTP 各登录一次）、`folders`（LIST + STATUS）、`scan`（某文件夹 UIDVALIDITY 之后的新 UID，首次或 UIDVALIDITY 变了时是最近 N 天；以及已存 UID 范围的 flags）、`fetch`（一批 UID：头、flags、BODYSTRUCTURE 里的附件列表、源码前 2 MB 交给 mailparser 解出 text/html）、`attachment`（按 part 取一个附件，上限 FILES_MAX_MB）、`flags`、`move`（UIDPLUS 的新 UID）、`expunge`、`send`（nodemailer 的 MailComposer 只生成一次报文：SMTP 发出，按需原样 APPEND 到已发送）、`watch`/`unwatch`（单独连接上的 IDLE，事件 `exists | expunge | flags | closed`）、`close`。错误是 `{code, message, definite?}`，code 为 `auth | tls | timeout | connect | notfound | toolarge | uidvalidity | send_failed | error`；发信时连接在 DATA 期间断开为 `definite: false`（服务器可能已经收下）。

**TLS 与超时**：每个账号的 IMAP、SMTP 各自选 `tls`（993/465 隐式 TLS）或 `starttls`（143/587，升级是强制的，服务器不支持就失败，不会明文发送密码）；没有明文选项。证书默认校验（`rejectUnauthorized`，TLS ≥ 1.2，SNI 用主机名），账号可以显式勾“允许自签名证书”。连接 20 s、问候 16 s、socket 空闲 120 s；Erlang 侧每个请求还有自己的期限（verify/folders 60 s，scan 120 s，fetch 180 s，send 180 s），超时就回 `timeout`（发信为结果未知）并让 sidecar 丢掉这个账号的连接。每个账号缓存一个 IMAP 连接，两分钟不用就关；同一账号的操作串行。

**不阻塞 BEAM**：`muse_mail_client` 是一个持有端口的 gen_server，请求多路复用：调用方自己编码请求帧（带唯一 id），服务器只写端口、记下 `{From, Timer}`；回复帧只读开头的 `{"id":N` 就原样交回调用方，由调用方解码（一批邮件可能几 MB）。端口第一次用到时才启动（没有 node 也能开机，请求返回 `unavailable`）；端口挂了，所有在途请求得到 `unavailable`、所有 watch 得到 `closed`，下次请求重启。启动方式与 PDF 辅助程序相同（`muse_pdf:sidecar_port/2`）：无 shell、参数数组、环境变量白名单（PATH、HOME、LANG、LC_ALL、TZ，加上 CA 相关的 NODE_EXTRA_CA_CERTS、SSL_CERT_FILE、SSL_CERT_DIR）。

**密码**：账号密码（授权码 / 应用专用密码）用 muse_vault（AES-256-GCM，`TOKEN_ENCRYPTION_KEY`）加密后存为 `secret`；只在请求帧里以明文出现。imapflow、nodemailer 都关掉了 logger，sidecar 不打日志，错误信息只有服务器的回复文字。页面、API、智能体只拿到 `muse_mail_accounts:public/1`（没有 `secret`，只有 `hasPassword`）。

**测试**：`sidecars/mail/tests/lib.test.mjs`（`npm test`：附件识别、文件夹角色、摘要、错误分类、MailComposer 生成的回复经 mailparser 解析回来的线程头和附件、只有 HTML 的邮件转文本）；Erlang 侧在 `sidecars/mail/tests/fake-sidecar.mjs` 上测：同样的帧和操作，“服务器”是测试写的 JSON 状态文件（`muse_mail_fake`），不联网。

## 8. 安全检查清单（每个模块的验收都要对照）

2026-10-23 做了一次独立只读审查（M8-2），问题已修复：

- [x] 所有秘密比较都用 `crypto:hash_equals`：访问 key、签名 URL、审批 hash（`muse_actions:decide/4`，原来是 `=/=`，已修）。会话 token 和 OAuth state 是按哈希或随机 id 查表，不做比较。
- [x] 错误响应不包含堆栈或上游响应体，日志只记录错误类别：
  - `muse_api`、`muse_agui_handler`、`muse_ui_b_upload` 原来记录完整 reason 和堆栈（可能带上含 cookie/Authorization 的 Req），已改为 `muse_http:class/1`；
  - 模型失败、工具失败、聊天启动失败原来会把任意 reason 用 `~p` 格式化后返回给用户，已改为固定文案，日志只记类别。
  - **有意保留的例外**（与 OpenMuse 一致）：搜索 MCP 的 HTTP 错误带上响应体（最多 500 字符），不含我们的凭据。（原来 Google API 错误也带 `error.message`，已随 Google 删除。）
- [x] docker、sidecar 调用一律用参数数组，环境变量用白名单：
  - docker 本来就是这样；桌面版的动作也一样：固定脚本 + 位置参数，键入的文字只作为一个 argv 元素；桌面版容器同样无网络、只读根、无 capability、不发布端口（X 只监听本地 socket）；
  - PDF sidecar 原来继承整个 BEAM 环境（含各类 API key 和加密 key），已改为只保留 PATH、HOME、LANG、LC_ALL、TZ；
  - 杀进程原来经过 `os:cmd`，已改为直接执行 `kill`。
- [x] 文件 id 必须通过 UUID 正则校验，路径要在根目录内，拒绝符号链接（files.py 用 `O_NOFOLLOW`，并配合 lstat 检查）。
- [x] 签名 URL 绑定路径，15 分钟过期。签名不区分 HTTP 方法，所以签名的 `/console` URL 也允许 POST 输入，这与 OpenMuse 的控制台设计一致。
- [x] 外部写操作只能通过审批路径执行：操作类型的 `execute/3` 只由 `muse_actions` 在批准后调用；agent 只能拒绝，不能批准。
- 其他：UI 动作都通过 `with_owner` 校验归属；表单 POST 依赖 Origin 校验加 SameSite=Lax cookie；`/upload` 没有单独限流，只有体积上限。
- [x] 内置邮件（M9-8）：邮箱密码只加密存放、从不返回；邮件 HTML 只在沙箱 iframe 里显示，`/mail-content/<id>/body` 自带 CSP（`sandbox`、`default-src 'none'`、默认只允许 data: 图片），从不在应用的源里渲染；附件下载沿用文件内容路由的规则（HTML/SVG 永不 inline，`nosniff`）；邮件内容交给智能体时标明不可信；智能体的每次发信都要审批，发送回执保证同一封不会发两次。
