# M0：四个最小真机实验与验收清单

状态：待执行。此文件是测试计划，不是通过记录。日期：2026-11-30。

## 0. 执行原则

只建设足够验证未知数的界面与适配器，不先做完整曲库产品。每个结论必须包含设备、OS、SDK、依赖版本、样本或服务版本、前置条件、操作脚本、实际日志和复现步骤。

结果只有四种：

- **Supported**：在声明的矩阵内通过。
- **Degraded**：存在明确可接受降级，UI/能力声明已定义。
- **Excluded**：已明确移出当前范围；必选功能不能未经确认这样处理。
- **Unverified**：仍未验证；不能用“系统应该处理”替代。

M0 出口：所有阻断项不再是 Unverified；Plex HTTP 转码等 v1 必选能力不能只留下协议占位。

## 1. 最小工程与设备

建议一个 workspace，包括 iOS/iPadOS 与原生 macOS 测试 app，四个独立实验页面；可复用 CoreModels、MediaIO、codec bridge 和 SQL migration，但不提前铺满全部 UI。

必须准备：

- iPhone 真机；iPad 自适应及外部文件能力至少做一台真机验证。
- 原生 macOS 真机；若发布 Intel 版本，至少验证一台受支持 Intel Mac。
- 最低支持 OS 与当前稳定 OS 的可用覆盖，记录实际未覆盖项。
- 同一 iCloud 测试账号下的两个设备，MusicKit 各设备授权。
- 允许测试的 PMS、局域网 WebDAV/NAS、Alist/云挂载；凭证不写入仓库或截图日志。
- 可控制响应的本地 HTTP 测试服务，用于 200/206/302/412/416/429、断连、变更内容等确定性故障。

模拟器可检查布局、SQL 和错误流程，不能替代真实音频、后台、文件授权和系统控制验收。

## 2. Spike 1：双引擎、系统媒体控制与队列边界

### 最小实现

- 三段逻辑队列：Native A → Apple Music B/C → Native D。
- 同一歌曲重复出现的另一组队列，用 QueueEntryID 验证映射。
- 唯一 Coordinator、两个 adapter、owned remote-command target token 列表、统一事件日志。
- 日志包含 monotonic time、generation、entryID、engine、phase、intent、authority；不包含 token 或用户秘密。

### 行为矩阵

| ID | 操作/场景 | 必须观察 |
|---|---|---|
| P01 | 前台顺序播放整队列 | entry 与实际声音一致；没有双引擎同时发声 |
| P02 | Native 播放时提前解析 AM 元数据 | 不调用激活音频的 prepareToPlay；Native 不被意外中断 |
| P03 | 各边界点击应用内下一首/上一首 | 正确 entry；旧任务不能覆盖新选择 |
| P04 | AM B→C 的自然切歌 | 全局游标随真实系统 entry 变化，不靠 Song ID 去重 |
| P05 | AM C→Native D 自然边界 | 记录框架真实终止表现；不把任意 paused 当曲终 |
| P06 | iOS 后台/锁屏、耳机 next/previous | 分别记录片段内与跨边界能力；不假定所有场景支持 |
| P07 | macOS 控制中心/菜单栏/媒体键 | 单一有效控制目标；元数据不来回抢写 |
| P08 | 切源准备中用户暂停、再跳曲 | pause 意图优先，旧准备完成不得发声 |
| P09 | 来电/系统中断、耳机拔出、路由改变 | 只在系统允许且用户意图仍是 play 时恢复 |
| P10 | MusicKit 授权撤销/曲目不可用/网络断开 | 有明确错误与可恢复操作，队列引用仍保留 |
| P11 | 重复/随机、长连续 AM 区间 | 全局语义统一；有界装载不越过 Native 边界 |
| P12 | 系统出现未映射 entry 或推荐内容 | 识别并停止/降级；不使用不存在的自动推荐开关 |

### 出口

发布一张具体 OS 行为支持表。系统跨边界控制无法可靠完成时，将 Degraded 行为写入产品规格；不能声称“逻辑队列统一”就证明系统 next 必然跨源。

## 3. Spike 2：Native 解码、Seek、接缝与生命周期

### 最小实现

随机访问链：MediaIO callbacks → ExtAudioFile → Float32 PCM → PlayerNode。

Opus：libopusfile → 同一 PCM/PlayerNode。FLAC 首先测试系统路径，只有明确失败条件才增加 libFLAC 后备。

先做 decode-only 导出/帧计数，再做离线渲染和真机播放。两层日志分离，避免把解码错误归因到输出节点。

### 样本集

使用合法测试音频或自行生成的参考 PCM，至少包括：

- FLAC/ALAC/WAV：16/24-bit，44.1/48/96/192 kHz；单声道/双声道；短文件与长文件。
- AAC：M4A 与 ADTS 分开；有效/缺失 priming 信息；短尾块。
- MP3：CBR/VBR、不同编码器元信息、缺少 gapless 信息的文件。
- Opus：pre-skip、尾部裁剪、非零头增益、R128、chained stream。
- 有意损坏和截断文件；极短曲目；元数据变化但音频未变的文件。
- 44.1 kHz 文件转换到 48 kHz client PCM，以及实际输出路由变更。

生成测试夹具可以使用开发机编码工具；这不意味着把 FFmpeg 等工具链接进发布应用。记录生成参数与预期有效帧数。

### 验收

| ID | 检查 | 通过条件 |
|---|---|---|
| A01 | 无损解码、关闭 DSP/SRC | 有效 PCM 和帧数与对应参考一致 |
| A02 | 有损解码/trim | 与明确的有效帧与同 decoder 连续输出对齐；不要求等于编码前原始 PCM |
| A03 | 源44.1k/client48k Seek | 使用源帧定位，媒体时间正确，没有 44100/48000 混算 |
| A04 | 首/中/尾、连续快速 Seek | 不重复裁剪、不丢当前 entry、不接收旧 generation |
| A05 | 两首预缓冲充足的接缝 | 渲染输出无额外插入/丢失帧；曲尾不补齐静音 |
| A06 | 缓冲耗尽与 EOF | 缺数据进入 buffering；只有真正 EOF 推进结束 |
| A07 | 同步读取被网络阻塞时取消 | 外部取消及时唤醒；无死锁、悬空回调或提前释放 |
| A08 | stop/seek 后缓冲生命周期 | 不重复归还、不修改仍排程的 PCM、不持续增长内存 |
| A09 | Gain/EQ/Opus 增益 | 无重复增益；没有把 dB/LUFS/peak 单位混用 |
| A10 | 切路由、休眠唤醒、媒体服务变化 | 重建新 generation；显示实际输出能力 |

初始排程参数 0.5 秒×3–4 块，测量后调整。固定快速操作脚本至少覆盖 seek→pause→next→play→stop 的交错；记录旧 generation 导致的新播放和重复推进次数，目标为 0。

### 路线决定

- 解码输出错误：修 decoder/元信息/trim/seek/SRC。
- 系统 FLAC 兼容性确有可复现缺口：启用 libFLAC 后备。
- PCM 正确且证实 PlayerNode 排程限制无法满足目标：才评估 SourceNode。
- 网络不足：改善预取与明确 buffering，不宣称更换节点能消除网络延迟。

## 4. Spike 3：WebDAV、Plex HTTP 转码与缓存

### WebDAV/缓存故障样本

| ID | 场景 | 必须通过 |
|---|---|---|
| N01 | 路径模式完整扫目录 | 音频媒体 GET=0；目录请求有界、可取消 |
| N02 | 云挂载慢目录/401/403/断连 | 不提交完整扫描、不批量删除未见歌曲 |
| N03 | FLAC 大图在 comment 前/后 | 预算不被大图放大；可信已读字段保留 |
| N04 | ID3 大 APIC、未支持 flags | partial/unsupported，不能把预算 EOF 当损坏 |
| N05 | 尾部 moov 大于64KiB、64位box、异常长度 | 无全量下载、无越界/死循环；明确降级 |
| N06 | Range 被忽略返回200 | 扫描头阶段取消，不将整文件自动缓存 |
| N07 | 错误206范围/total/body长度 | 不提交错误 extent |
| N08 | 跨host302 | 目标未收到来源 Authorization/Cookie/token；重定向次数有界 |
| N09 | 412/416、同URL中途换文件 | 旧新 revision 不混合；按规则重新解析 |
| N10 | 429/503、过期临时URL | 遵从退避；只有确认为临时链接失效时有限刷新 |
| N11 | 稀疏洞、重复范围、中断后重启 | 不误判完整；只读经过验证的覆盖 |
| N12 | 最后路径rename前后终止进程 | 不出现 ready 指向半文件；孤儿最终文件可核验恢复 |
| N13 | 列表/详情/播放同时要同一标签 | single-flight；负缓存生效；播放优先 |
| N14 | 空间不足、LRU、正在播放的缓存 | 不删活跃或pin资源；停止背景写入并可恢复 |

用请求日志同时记录应用接受的载荷与实际传输字节；取消时少量在途数据不算成“严格网络零超额”的虚假保证。

### Plex 转码是阻断项

| ID | 场景 | 必须通过 |
|---|---|---|
| X01 | 对目标PMS强制音频转码 | 得到实际支持的 HTTP MP3；核验容器，不能只看扩展名 |
| X02 | AudioFileStream+AudioConverter 喂同一PlayerNode | 连续播放、短时缺包恢复、真实EOF；无第三套播放器 |
| X03 | offset到开头/中间/接近尾部 | 新会话生成新generation；记录实际定位偏差，不宣称样本精准 |
| X04 | 连续Seek/换曲/断网/取消 | 旧流不串音；无无限重试和持续遗留的旧转码任务 |
| X05 | 服务器返回HLS/fMP4/TS或禁止转码 | 明确unsupported；可直接解码时回退Direct Play，不误投给MP3/ADTS parser |
| X06 | 同一来源Direct与transcode | 独立representation/revision；转码缓冲不成为原文件离线缓存 |

记录 PMS 版本、API版本、decision/start参数、profile、响应容器、实际码率和清理方式。MP3候选通过后，AAC/ADTS可按同一门槛增加；目标版本不能提供所需HTTP音频时，M0不得宣称该必选功能已完成。

## 5. Spike 4：跨设备用户资产与未解析引用

### 最小实现

CloudKit private zone；1个来源逻辑记录、1个未解析user_asset、1个playlist和item；本机SQLite与dirty版本、CK serialization持久化；不做秘密自动同步。

### 验收矩阵

| ID | 场景 | 必须通过 |
|---|---|---|
| C01 | item先到、source和索引未到 | 可创建占位并显示快照，应用不崩溃、不丢条目 |
| C02 | 新设备连接同步来源 | 使用已有sourceUUID绑定；不创建重复身份 |
| C03 | Mac本地文件在iPhone不存在 | 条目可见且不可用；不伪造文件访问权或同曲替代 |
| C04 | 两端离线各添加不同item | 两项都保留，包括同歌重复加入 |
| C05 | 同item并发移动、相同order_key | 确定性收敛；无唯一约束导致写入失败 |
| C06 | 一端删除、另一端旧移动/旧记录回来 | 墓碑不被旧修改复活 |
| C07 | 两端分别修改title和artist override | 按字段保留；恢复inherit也会同步 |
| C08 | SQL提交后、登记CK pending前退出 | 重启由dirty记录补登记 |
| C09 | 上传期间又发生本地编辑 | 旧回执不清除新修改 |
| C10 | 本机断开、全设备来源移除 | 两种操作语义分离；歌单引用不会被扫描级联删除 |
| C11 | iCloud退出/换账号/暂不可用 | 旧空间不自动发送到新账号；离线本地可用 |
| C12 | serverRecordChanged与重试 | 合并至最新server record/system fields，不无限重复旧change tag |

无需实现完整序列CRDT；但必须用确定性规则通过这些场景。CloudKit传输成功不等于业务合并正确。

## 6. 测量记录模板

每项使用以下模板，实测前保持 Unverified：

```text
Case ID:
Result: Unverified / Supported / Degraded / Excluded
Build commit:
Xcode / SDK / dependencies:
Device / OS:
Provider / PMS / NAS version:
Fixture ID and checksum:
Cache / network / authorization preconditions:
Exact action script:
Observed events and audio/data outcome:
Metrics (p50/p95, bytes, requests, peak memory):
Evidence paths (redacted):
Fallback / product statement:
Decision and follow-up owner:
```

## 7. M0 交付清单

- 四个能重新运行的最小实验，来源与凭证配置不提交仓库。
- 样本manifest及合法生成说明；解码/渲染参考输出及校验信息。
- OS/PMS/音频格式支持矩阵，包含降级与未支持变体。
- NowPlaying归属与系统命令矩阵。
- 完整/部分/失效缓存的故障恢复记录。
- CloudKit冲突与杀进程窗口的结果。
- 对 `ARCHITECTURE.md` 的局部修订清单：只记录实测影响的选择，不凭失败重新扩成大型平台。

M1 仅在 M0 阻断项有明确结论后开始。已经在本次文档交付中运行的 SQL 检查见 `validation.json`；它不替代上述真机实验。
