下面是可直接作为项目基线的**最终冻结版设计与实施方案**。它以你已经确定的范围为准：**独立开发、iOS/iPadOS 18+ 与原生 macOS 15+、首版包含 Local / WebDAV / Plex / Apple Music、暂不实现 S3**。

完整文档和附件已经整理好：

- [ARCHITECTURE.md](https://chatgpt.com/library?file_id=libfile_fde3_f-d20ae684c6988191810c40e577c8c3fb_41fe91f5decc8191bc7939b35eb78ede&account_id=personal)：完整设计文档。
- UnifiedMusic_Design_v1.zip[UnifiedMusic_Design_v1.zip](sandbox:/workspace/scratch/d11e72033e61/unified-music-design-v1/UnifiedMusic_Design_v1.zip)：完整附件包，适合直接放入工程。
- schema.sql[schema.sql](sandbox:/workspace/scratch/d11e72033e61/unified-music-design-v1/schema.sql)：完整参考表结构、索引和触发器。
- CoreContracts.swift[CoreContracts.swift](sandbox:/workspace/scratch/d11e72033e61/unified-music-design-v1/CoreContracts.swift)：领域模型与核心协议。
- M0_ACCEPTANCE.md[M0_ACCEPTANCE.md](sandbox:/workspace/scratch/d11e72033e61/unified-music-design-v1/M0_ACCEPTANCE.md)：四个真机 Spike 的操作与验收清单。

参考 SQL 已完成 **12 组数据完整性检查**。Swift/Apple SDK 编译、真机音频、实际 NAS/PMS 和双设备 CloudKit 验证仍属于 M0，本文不会将它们写成已完成结果。

---

# 一、产品定位与首版范围

## 1.1 产品定位

这是一款**以本地资料库为中心的多来源音乐播放器**。

用户浏览、搜索、编辑歌单、收藏和修改元数据，都先作用于本机 SQLite。各音源负责提供身份、元数据、可播放资源与必要的同步能力。

产品体验的重点是：

- 打开应用即可浏览已有曲库，不等待网络。
- 不同来源的歌曲可以出现在同一歌单和播放队列。
- 用户始终知道当前播放的是哪个来源、哪种格式。
- 来源失联、授权过期、目录移动时，用户的歌单和编辑仍然保留。
- Apple Music 与 Native 播放能力的差别在界面中准确表达。

## 1.2 v1.0 能力边界

| 领域 | 首版交付 |
|---|---|
| Local | macOS 文件夹引用与监听；iOS Files 外部目录引用、沙盒导入 |
| WebDAV | 路径优先建库、可选预算内标签嗅探、Range 播放、原文件离线 |
| Plex | PIN 授权、服务器连接选择、音乐元数据及已有统计镜像、Direct Play、经过验证的 HTTP 音频转码、原文件离线 |
| Apple Music | 用户资料库镜像、目录检索、MusicKit 播放 |
| 队列 | 混合来源队列、重复与随机播放、来源切换、失败恢复 |
| Native 音频 | 条件明确的 Gapless、EQ、响度补偿、预缓冲、Seek |
| 本地资料库 | SQLite/GRDB、WAL、FTS5、中文与拼音搜索 |
| 跨设备 | 混合歌单、收藏/评分、手动文本元数据覆盖、来源逻辑配置 |
| 体验 | macOS 三栏与菜单栏播放器；iPhone Mini Player；iPad 自适应布局；歌词、封面颜色、可用波形 |
| 扩展接口 | CarPlay、WidgetKit、OpenSubsonic 等保留接入边界 |

**首版不做：**

- S3、SigV4、Inventory。
- WebDAV/Plex 凭证自动跨设备同步。
- 全量下载远程音乐进行标签、响度或波形分析。
- 完整录音编目、字段级证据审计、复杂自动匹配系统。
- 通用 HLS/DASH 解复用。
- 将 Plex 实时转码缓冲自动认定为离线下载。
- Native 与 MusicKit 之间的样本级 Gapless、crossfade 或统一 DSP。
- bit-perfect、独占输出、逐曲自动切换硬件采样率的承诺。

“无限制离线”定义为：**应用不额外限制下载曲数或时长**，仍受磁盘空间、来源权限和服务器能力约束。Apple Music 受保护音频不进入本应用的文件缓存。

---

# 二、系统分层与 SPM 模块

## 2.1 架构图

```mermaid
flowchart TD
    App["iOS / macOS App Targets"] --> UI["AppUI"]
    App --> Services["AppServices"]

    Services --> Storage["Storage"]
    Services --> Providers["SourceProviders"]
    Services --> Audio["AudioEngine"]
    Services --> Scraper["Scraper"]

    Providers --> IO["MediaIO"]
    Audio --> IO
    Audio --> Codecs["MediaCodecs"]
    Scraper --> IO
    Scraper --> Codecs

    UI --> Models["CoreModels"]
    Storage --> Models
    Providers --> Models
    Audio --> Models
    Scraper --> Models
    IO --> Models
```

这些是模块边界，**不要求每个模块独立建仓库或独立发布版本**。首版可以在一个本地 SPM package 中按 target 划分，C/C++ 桥接按构建需要单独处理。

## 2.2 模块职责

| 模块 | 主要职责 |
|---|---|
| **CoreModels** | 稳定身份、领域值模型、能力描述、错误、跨模块接口；不依赖 GRDB、SwiftUI 或 MusicKit 对象 |
| **Storage** | SQLite/GRDB、迁移、资料库查询、用户资产、搜索投影、扫描和缓存索引 |
| **Storage 内 CloudSync target** | CloudKit DTO、冲突合并、待同步状态、CKSyncEngine 持久化 |
| **SourceProviders** | 来源授权、枚举、搜索、来源身份、播放资源解析 |
| **MediaIO** | HTTP、重定向、请求调度、Range、缓存区间、下载、可取消的同步读取桥 |
| **MediaCodecs** | AudioToolbox 适配、TagLib/libopusfile/libFLAC 的 C ABI 桥、有限远端标签解析 |
| **AudioEngine** | Coordinator、Native/MusicKit 引擎、排程、时间映射、音频会话、系统媒体控制 |
| **Scraper** | MusicBrainz/Catalog/CAA/LRCLIB 补全、封面派生、中文与拼音分析 |
| **AppUI** | SwiftUI 页面、特性 ViewModel、平台布局、无障碍 |
| **AppServices** | 依赖装配、服务启动、生命周期；不维护第二套业务状态 |

### 两条重要限制

**第一，一个进程只有一个 `PlaybackCoordinator`。**\
macOS 多窗口与菜单栏播放器共享它，不能各自实例化播放器。

**第二，View 不直接访问 Provider。**\
列表和详情消费本地查询结果；补全任务经过统一调度与去重，不能每个 `onAppear` 都发起网络请求。

## 2.3 Swift 6 并发边界

- `PlaybackCoordinator`：`@MainActor @Observable`。
- 引擎控制入口：`@MainActor`。
- 扫描、缓存、网络与任务调度：actor 或明确的串行所有权。
- `AudioFile/ExtAudioFile` 阻塞操作：专用工作线程或队列。
- C/C++ handle：留在桥接层，不暴露给业务 Swift。
- 跨隔离域传输：`Sendable` 值模型、错误和事件。

不能用 `Task.detached` 加信号量等待网络来冒充专用解码线程。阻塞 Swift 协作线程池可能破坏任务的前进性。[developer.apple.com](https://developer.apple.com/videos/play/wwdc2021/10254/?utm_source=chatgpt.com)

---

# 三、领域模型与多音源协议

## 3.1 四类身份必须分开

| 身份 | 含义 | 是否跨设备共享 |
|---|---|---|
| `logical_track` | 本机认为可以放在同一组浏览的曲目/版本 | 首版不共享 |
| `source_track` | 某个来源中的具体对象 | 各设备独立索引 |
| `asset_revision` | 一种播放表示的具体字节版本 | 不同步缓存实体 |
| `SourceItemRef` | 用户收藏、歌单和覆盖所指向的可移植来源引用 | 共享 |

稳定引用定义为：

```text
SourceItemRef =
    sourceUUID
  + namespace
  + opaque remoteID
```

例如，Apple Music 的资料库歌曲与目录歌曲使用不同 namespace。Plex ID 在对应服务器来源内解释；WebDAV 使用逻辑根目录下的规范化资源标识。

**临时签名 URL、当前最快服务器地址、文件标题都不能成为资源身份。**

`QueueEntryID` 则在每次入队时生成。同一首歌重复出现三次，需要三个不同队列条目 ID。

## 3.2 多来源合并策略

首版采用保守策略：

1. 新发现的来源条目默认独立。
2. `match_key` 用于候选分组与折叠提示。
3. 有充分证据或用户确认后，才关联到同一本机 `logical_track`。
4. 原始来源行始终保留。
5. 重分组不改变用户歌单原本指向的来源。

同名、相同 ISRC 或相同 recording 标识，不直接被当作“同一母带”的证明。

收藏、评分与手动覆盖默认作用于**当前来源版本**，不因为 UI 折叠就自动传播到所有来源。

## 3.3 Provider 协议

```swift
public protocol MusicSourceProvider: Sendable {
    func capabilities(
        sourceID: UUID
    ) async throws -> ProviderCapabilities

    func scanPage(
        _ request: ScanRequest
    ) async throws -> ScanPage

    func resolve(
        _ reference: SourceItemRef,
        purpose: ResolvePurpose
    ) async throws -> PlaybackPlan
}
```

协议中的能力按当前账号、权限和服务器返回动态判断，不能只根据来源类型永久设定。

`ScanPage` 必须区分：

- 还有下一页。
- 完整范围枚举成功。
- 增量同步完成。

空页不自动代表“扫描成功且远端为空”。

`PlaybackPlan` 只有两种顶层路由：

```swift
public enum PlaybackPlan: Sendable {
    case native(NativeAssetDescriptor)
    case appleMusic(MusicKitItemDescriptor)
}
```

Native 描述中再区分：

- 具有文件语义的随机访问资源。
- 没有稳定长度或字节 Seek 能力的顺序转码流。

---

# 四、SQLite 核心设计

## 4.1 数据库配置

采用：

- GRDB `DatabasePool`。
- WAL。
- 每条连接开启 `foreign_keys`。
- 默认 `synchronous=NORMAL`。
- 扫描和投影采用短批量事务。
- 图片和音频存文件，数据库保存身份、路径、状态与小型派生数据。

WAL + NORMAL 可以承受应用进程崩溃；断电或操作系统崩溃时，最近提交仍可能回滚。需要更强持久性时评估 FULL，不能把两种故障混为一谈。[www.sqlite.org](https://www.sqlite.org/pragma.html?utm_source=chatgpt.com)

常规 GRDB SPM 默认使用系统 SQLite，不自动携带最新版 SQLite。最低支持系统上的 SQL、FTS5 和迁移能力必须实际验证。[raw.githubusercontent.com](https://raw.githubusercontent.com/groue/GRDB.swift/master/Documentation/CustomSQLiteBuilds.md?utm_source=chatgpt.com)

## 4.2 表结构总览

最终参考模型为 **17 张普通表 + 1 张 FTS5 虚拟表**。

| 表 | 职责 | CloudKit |
|---|---|---|
| `source_instance` | 来源 UUID、类型、逻辑身份、无秘密配置 | 同步 |
| `source_binding` | 本机 endpoint、凭证查询键、bookmark、连接状态 | 不同步 |
| `logical_track` | 本机曲目/版本分组 | 不同步 |
| `source_track` | 来源对象、原始元数据、有效展示字段、扫描状态 | 不同步 |
| `asset_revision` | 内容版本、播放表示、验证器、物理规格 | 不同步 |
| `user_asset` | 稳定来源引用、收藏、评分、覆盖、展示快照 | 用户字段同步 |
| `playlist` | 用户歌单、字段版本、墓碑 | 同步 |
| `playlist_item` | 歌单条目、位置、引用、快照、墓碑 | 同步 |
| `scan_scope` | 扫描范围及已提交游标 | 不同步 |
| `scan_run` | 单次扫描的 generation、状态、恢复位置 | 不同步 |
| `media_cache` | 内容版本对应的缓存文件与完成状态 | 不同步 |
| `cache_extent` | 已验证字节区间 | 不同步 |
| `search_document` | 完整且有版本的搜索投影 | 不同步 |
| `search_fts` | FTS5 索引 | 不同步 |
| `cloud_record_state` | dirty/确认版本、CKRecord system fields | 不同步 |
| `local_state` | CKSyncEngine 状态、逻辑时钟、队列快照 | 不同步 |
| `work_item` | 有界持久化补全与派生任务 | 不同步 |
| `derived_asset` | 封面、缩略图、颜色、歌词、波形 | 不同步 |

`UnifiedAlbum` 和 `UnifiedArtist` 首版可以是基于来源 collection key 的查询模型，不强制立即增加一套跨来源规范化实体系统。

## 4.3 核心关系与约束

### 来源对象身份

```sql
UNIQUE (
    source_instance_id,
    remote_namespace,
    remote_id
)
```

### 字节版本身份

```sql
UNIQUE (
    source_track_id,
    representation_key,
    revision_key
)
```

`representation_key` 区分原始文件、不同 part 和转码输出。相同 URL 不证明内容相同，更换 URL 也不一定代表内容变化。

### 用户引用独立存活

`user_asset` 保存完整 `SourceItemRef`，同时拥有：

```sql
resolved_source_track_id INTEGER
    REFERENCES source_track(id)
    ON DELETE SET NULL
```

这个字段只是本机加速绑定，不进入 CloudKit。

因此，新设备尚未扫描、尚未授权，或者缺少 Mac 本地文件时，歌单条目仍可显示快照，只是暂时不可播放。

### 歌单允许重复和并发位置冲突

不得添加：

```sql
UNIQUE(playlist_id, user_asset_id)
```

用户可以重复添加同一首歌。

也不对 `order_key` 设置唯一约束。离线并发出现相同位置键时，按条目 UUID 提供确定性顺序。

### 删除规则

- 来源失联：改变可用性。
- 本机断开来源：改变 `source_binding`。
- 来源索引清理：允许清理可重建行。
- 用户歌单、收藏、覆盖：保留。
- 用户明确删除歌单或条目：生成同步墓碑。

禁止从来源删除一路级联删除用户歌单。

## 4.4 元数据覆盖

有效值按以下顺序解析：

**用户覆盖 → 已验证来源值 → 可信补全 → 路径推断。**

覆盖字段支持三态：

```json
{
  "title": {
    "mode": "set",
    "value": "用户标题",
    "version": {"counter": 31, "device": "device-uuid"}
  },
  "genre": {
    "mode": "inherit",
    "version": {"counter": 32, "device": "device-uuid"}
  }
}
```

- `inherit`：继承来源。
- `set`：使用用户值。
- `clear`：明确清空允许为空的字段。

来源原始值持续更新。“恢复来源值”也是一次带版本的用户操作，不能简单删除 JSON key 后失去同步证据。

---

# 五、双播放引擎与状态机

## 5.1 Coordinator 是唯一权威

Coordinator 维护：

- 全局逻辑队列。
- 当前 `QueueEntryID`。
- 用户播放意图。
- 实际播放阶段。
- 当前引擎。
- generation。
- 系统控制发布责任。

用户意图与实际状态分开：

```text
intent: play / pause

phase:
idle / resolving / preparing / playing / paused
buffering / seeking / switching / interrupted / failed
```

网络恢复和系统中断结束，都不能覆盖用户刚刚做出的暂停。

```mermaid
stateDiagram-v2
    direction TB

    [*] --> Idle
    Idle --> Resolving: 播放
    Resolving --> Preparing: 解析成功
    Preparing --> Playing: 就绪且意图为播放
    Preparing --> Paused: 意图为暂停

    Playing --> Paused: 用户暂停
    Paused --> Playing: 用户继续

    Playing --> Buffering: 暂时缺数据
    Buffering --> Playing: 数据恢复

    Playing --> Seeking: 定位
    Seeking --> Preparing: 新时间线

    Playing --> Switching: 跨引擎边界
    Switching --> Preparing: 交接完成

    Playing --> Interrupted: 系统中断
    Interrupted --> Preparing: 允许恢复

    Resolving --> Failed: 不可恢复错误
    Preparing --> Failed: 准备失败
    Failed --> Resolving: 重试或有界跳过
```

## 5.2 引擎接口

```swift
@MainActor
public protocol PlaybackEngine: AnyObject {
    var kind: EngineKind { get }
    var events: AsyncStream<EngineEvent> { get }

    func prepare(
        _ batch: EngineBatch,
        context: PlaybackContext
    ) async throws

    func append(
        _ entries: [PreparedEntry],
        context: PlaybackContext
    ) async throws

    func play(context: PlaybackContext) async throws
    func pause(context: PlaybackContext) async
    func seek(
        to seconds: TimeInterval,
        context: PlaybackContext
    ) async throws
    func stop(context: PlaybackContext) async
}
```

所有异步结果携带 generation、batchID 和相应条目 ID。

**预加载下一首失败，不能误停当前歌曲。**错误事件必须说明失败条目：

```swift
case failed(entryID: UUID?, failure: PlaybackFailure)
```

只有整个引擎故障才使用 `nil`。

## 5.3 NativeAudioEngine：两种输入，共用 PlayerNode

### A. 随机访问文件

适用于本地文件、完整缓存、具备可靠文件语义的 Range 资源：

```text
MediaIO
→ AudioFileOpenWithCallbacks
→ ExtAudioFileWrapAudioFileID
→ Float32 PCM
→ AVAudioPlayerNode
→ Gain / EQ
→ Mixer / Output
```

系统优先验证 AAC、ALAC、MP3、WAV、AIFF、FLAC。FLAC 有实际兼容性缺口时再增加 libFLAC 后备。Ogg Opus 使用 libopusfile。

`ExtAudioFile` 可以包装已有音频文件对象，并按客户端格式进行转换。Seek 参数使用**源文件帧坐标**，不是转换后的 PCM 坐标。[developer.apple.com](https://developer.apple.com/documentation/audiotoolbox/extaudiofilewrapaudiofileid\(_:_:_:\).md?utm_source=chatgpt.com)

具体约束：

- `getSize` 返回整个对象长度。
- 缓存缺块可以等待，但只在解码 worker 上等待。
- 暂时无数据、取消、失败不能伪装成 EOF。
- read、seek、dispose 串行。
- 取消从阻塞队列外部置位并唤醒。
- 有效 priming/remainder 信息按系统机制处理，避免二次裁剪。[developer.apple.com](https://developer.apple.com/documentation/audiotoolbox/kextaudiofileproperty_packettable.md?utm_source=chatgpt.com)

### B. Plex 顺序 HTTP 转码

动态转码流不能直接伪装成有稳定长度、可任意字节 Seek 的文件。

采用：

```text
URLSession
→ AudioFileStream
→ 有界音频 packet 缓冲
→ AudioConverter
→ Float32 PCM
→ 同一 AVAudioPlayerNode
```

Plex 当前公开 API 支持 HTTP 二进制转码响应，以及按秒计算的 `offset`。首版将范围收口为**通过 M0 验证的 MP3 HTTP 音频转码**；AAC/ADTS 按同样门槛开启。具体 profile、端点组合与最低 PMS 版本由实测固定。[developer.plex.tv](https://developer.plex.tv/pms/?utm_source=chatgpt.com)

转码 Seek 的实现是：

1. 增加 generation。
2. 取消旧 HTTP 流和转码会话。
3. 清空旧 parser、converter 和未播放 PCM。
4. 按目标时间 offset 建立新会话。
5. 重新预缓冲并建立时间锚点。

不拼接 Seek 前后的转码字节，不宣称它具有原文件的样本级定位或 Gapless 能力。

这仍然只有两个全局播放引擎。新增的是 Native 内部的输入适配器。

## 5.4 PlayerNode 排程

初始采用约 **0.5 秒一块、预排 3–4 块**，随后按测量调整。

必须满足：

- 当前曲结束前排入下一曲首块。
- 自然切曲不调用 `stop()`。
- 曲尾不足一块时使用真实 `frameLength`，不补静音。
- 已排程 buffer 在完成消费生命周期前不能重用。
- 数据消费、渲染完成与实际播放完成分别处理。

Apple 文档明确支持片段紧接前一段排程，同时规定 `stop()` 会清空调度并重置播放器时间线。[developer.apple.com](https://developer.apple.com/documentation/avfaudio/avaudioplayernode.md?utm_source=chatgpt.com)

每个曲段保存：

```text
entryID
generation
playerStartFrame
mediaStartTime
frameCount
playerSampleRate
```

位置换算：

\[
t_{\text{media}}
=
t_{\text{mediaStart}}
+
\frac{f_{\text{player}}-f_{\text{playerStart}}}
     {R_{\text{player}}}
\]

一个 `baseSampleOffset` 只够表达单曲的一段，不能独立描述跨曲持续时间线。

## 5.5 Gapless 与音质声明

原生稳定文件在以下条件下验证样本连续播放：

- 预缓冲充分。
- 编码延迟与尾部裁剪信息有效。
- 输出 PCM 格式兼容。
- 路由稳定。

队列内采用稳定处理格式，必要时 SRC；不同时承诺逐曲改变硬件采样率和无缝。

Apple Music 片段内部交给 MusicKit。跨引擎承诺状态正确、可恢复、避免同时发声，**不承诺样本级无缝**。

音质页面分别展示：

**来源规格 → 实际传输表示 → PCM 处理 → DSP/SRC → 系统输出路由。**

Plex 已转成 MP3 时不能继续显示“正在 FLAC 无损播放”。无损来源也不自动等于端到端 bit-perfect。

---

# 六、MusicKit 与 NowPlaying 控制权

## 6.1 连续 Apple Music 片段

Coordinator 将混合队列中当前连续的 Apple Music 区间映射为显式有限队列。

- 保留 MusicKit entry 与 `QueueEntryID` 映射。
- 重复歌曲不能只按 Song ID 匹配。
- 有界补充只发生在当前 Apple Music 区间内。
- 全局 repeat/shuffle 由 Coordinator 定义，避免两套语义竞争。
- 应用不自动追加推荐，不使用未经公开 API 确认的“关闭系统自动推荐”属性。[developer.apple.com](https://developer.apple.com/documentation/musickit/musicplayer/state-swift.class.md?utm_source=chatgpt.com)

`prepareToPlay()` 会中断活跃的 nonmixable 音频会话，因此音频准备必须发生在交接阶段。提前解析元数据可以，提前激活 MusicKit 音频不可以。[developer.apple.com](https://developer.apple.com/documentation/musickit/musicplayer/preparetoplay\(\).md?utm_source=chatgpt.com)

## 6.2 系统媒体控制分工

| 当前引擎 | NowPlaying 元数据 | 远程命令 |
|---|---|---|
| Native | 本应用唯一 adapter 发布 | 本应用持有 token 的 handler 转发 Coordinator |
| Apple Music | MusicKit 管理 | MusicKit 处理，应用观察并回填状态 |

交接规则：

- 进入 MusicKit 前停止 Native 发声与定时发布。
- 只撤销本应用持有的 remote-command targets。
- 禁止使用 `removeTarget(nil)`。
- MusicKit 活跃时，不反复抢写标题、elapsed 或命令启用状态。
- 回到 Native 后，再恢复本应用发布与命令处理。

**不存在可依赖的公开原子控制权转移 API。**锁屏、耳机 next/previous 跨 Apple Music 片段边界必须形成 M0 行为矩阵；不可靠时采用明确降级。

macOS 的 Native 音量滑杆只控制 Native 引擎；Apple Music 播放时使用系统/设备音量交互，不自动修改全系统音量伪装成应用音量。

---

# 七、扫描、WebDAV、缓存与刮削

## 7.1 增量扫描与防误删

每个扫描范围拥有独立 `scan_scope` 和 generation，例如：

- 一个本地根目录。
- 一个 Plex 音乐 section。
- 一个 WebDAV 根或明确分区。

分页结果可以立即入库，但**只有完整枚举成功**才能在最终事务中：

1. 标记本范围未见对象。
2. 提交 cursor/generation。
3. 将运行标记为 completed。

失败、取消、权限错误、卷拔出、来源离线都不能触发缺失清扫。

Delta 只应用明确的变化。对于不提供一致快照的来源，第一次缺失先标记待复核，后续完整扫描仍缺失再确认；用户歌单始终保留。

macOS FSEvents 是变更提示，不是永久完整日志。iOS 使用前台恢复校验与系统允许的后台批次，不承诺常驻扫描。

## 7.2 WebDAV 双模式

### 路径优先模式

默认用于 Alist、云盘挂载或未知上游：

- `PROPFIND Depth:1`。
- 有界目录遍历。
- 路径与文件名建库。
- 扫描阶段不请求音频文件字节。
- 主动播放时复用已有读取数据补充标签。

### 标签嗅探模式

用于用户选择的 NAS：

- 只处理新增或版本变化对象。
- 按格式识别后定点读取。
- 允许头、尾与必要 offset。
- 预算不足时保留部分结果。

**初始策略参数：**

| 项目 | 初始值 |
|---|---|
| 云挂载背景目录并发 | 每源 1 |
| NAS 标签并发 | 每源 2 |
| NAS 背景请求速率 | 初始每秒 2 次 |
| 单任务载荷预算 | 默认 128 KiB，可配置到 256 KiB |
| 单任务读取请求 | 最多 4 次 |
| 每次请求重定向 | 最多 3 跳 |
| 嗅探超时 | 15 秒 |

这些是项目起始策略，不是所有网盘的“安全 QPS”保证。播放优先，后台任务让出资源，429/503 遵循服务端退避要求。

## 7.3 TagLib 与远端解析器

分工冻结为：

- **本地完整文件、完整已验证缓存：TagLib。**
- **远端预算嗅探：有限格式、有限字段的只读解析器。**

TagLib 当前 FLAC/MP4 实现存在先读取较大数据块再解析的路径，因此简单截断 IO 不保证优雅返回已读标签。[github.com](https://github.com/taglib/taglib/blob/master/taglib/flac/flacfile.cpp?utm_source=chatgpt.com)

远端解析器：

- FLAC 跳过图片与无关 block。
- ID3 只处理已支持版本与 flags，跳过大 APIC。
- MP4 按真实 box 边界和长度行走，跳过 covr。
- 检查越界、整数溢出、嵌套深度与异常长度。
- 未支持结构返回 partial/unsupported。
- 不承诺固定 128 KiB 覆盖某个比例。
- 不以代码行数作为正确性目标。

预算耗尽不是 EOF，也不是“文件没有标签”。

## 7.4 HTTP 与缓存版本

| 情况 | 处理 |
|---|---|
| `206` | 校验 Content-Range、总长度、body 长度和版本 |
| 扫描 Range 返回 `200` | 在响应头阶段取消，不意外下载整首 |
| `401/403` | 区分授权、权限和已确认的临时链接失效 |
| `412/416` | 重新确认版本与长度，有界重试 |
| `429/503` | 尊重 Retry-After、退避、降低背景负载 |
| 跨 host `302` | 移除来源 Authorization、Cookie、token，重新建立请求 |

强 ETag 可以用于 If-Range；弱 ETag 不能承担同样保证。缺少可靠验证器时，不跨会话长期拼接未完成缓存。[www.rfc-editor.org](https://www.rfc-editor.org/rfc/rfc9110.html?utm_source=chatgpt.com)

缓存身份包含：

```text
来源对象
+ 播放表示
+ 内容版本
```

`cache_extent` 保存不重叠的半开区间 `[start,end)`。只有覆盖表证明数据存在，才能读取；稀疏洞不能当成零返回。

完整离线提交需要：

1. 同一版本的全部区间齐全。
2. 长度与必要校验通过。
3. 最终文件原子提交。
4. 数据库标记 ready。
5. 后续打开不再补网络。

`downloaded_bytes == total_bytes`、文件存在、播放到结尾，都不能单独证明完整。

## 7.5 刮削与歌词

元数据补全顺序：

- Local：嵌入标签/封面/歌词 → 路径推断 → 外部补全。
- WebDAV：路径 → 预算内标签 → 按需补全。
- Plex：复用 PMS，正常元数据不重复刮削。

MusicBrainz 使用共享限速和可联系 User-Agent。LRCLIB 当前有速率限制，应按需请求、缓存无匹配并遵循 Retry-After；不在首次挂库时批量查询所有歌词。[MusicBrainz](https://musicbrainz.org/doc/MusicBrainz_API/Rate_Limiting?utm_source=chatgpt.com)

任务携带目标 UUID 与版本。写回前再次核对，防止旧请求覆盖用户的新编辑。

歌词区分：

- 同步歌词。
- 普通歌词。
- 纯音乐。
- 无匹配。

Live、Remaster 和不同录音版本不自动共用时间轴。

---

# 八、中文搜索、响度、波形与封面

## 8.1 中文与拼音索引

以“周杰伦”为例：

| 索引字段 | 内容 |
|---|---|
| 原文/自然词 | `周杰伦` |
| 单字 | `周 杰 伦` |
| 相邻双字 | `周杰 杰伦` |
| 拼音音节/全拼 | `zhou jie lun zhoujielun` |
| 首字母 | `zjl` |

先写基础原文索引，再后台增强。任务携带：

```text
sourceTrackUUID
metadataVersion
analyzerVersion
```

提交前确认版本仍匹配。`search_document` 和对应 external-content FTS 在同一事务更新，并提供增改删同步与首次 rebuild。[www.sqlite.org](https://www.sqlite.org/fts5.html?utm_source=chatgpt.com)

搜索排序优先原文完整匹配，再自然词、双字和拼音，单字降权。多音字与特殊艺人读音通过有限别名修正。

## 8.2 Native 响度补偿

提供：

- 关闭。
- Track。
- Album。

保存增益值、参考类型、作用范围、峰值及单位、来源、分析版本，以及解码器是否已应用部分增益。

混合歌单优先 Track，完整专辑可选 Album；没有可信信息时正常播放，不为了分析自动下载远程整曲。

Opus 头增益与 R128 增益必须明确分工，避免重复应用。[www.opus-codec.org](https://www.opus-codec.org/docs/opusfile_api-0.12/group__stream__decoding.html?utm_source=chatgpt.com)

不承诺与 Apple Music 精确统一到 −16 LUFS，也不将增益 dB 当作实测 LUFS。

## 8.3 波形

- Plex：请求可用的 levels 数据，按 dB 响度包络处理。
- Local：完整数据可用后低优先级生成。
- WebDAV：完整缓存或实际覆盖全时间区间后生成。
- Apple Music：普通进度条。

Plex 的 levels 不是 PCM 峰值，也不是整首 integrated LUFS；不可用时直接降级，不触发全曲下载或服务端分析。[developer.plex.tv](https://developer.plex.tv/pms/?utm_source=chatgpt.com)

## 8.4 封面

- 完整原图按内容哈希保存。
- 缩略图 key 包含哈希、像素档位与处理版本。
- 实际尺寸按 `显示点数 × displayScale` 选择。
- 主色提取使用约 64 px 小图。
- 列表只消费缩略图。
- ImageIO 直接下采样，避免完整解码后再缩小。[developer.apple.com](https://developer.apple.com/documentation/imageio/kcgimagesourcethumbnailmaxpixelsize?changes=_5_9\&utm_source=chatgpt.com)

160 px、约 768 px 可以作为缓存档位，但不能作为所有设备和窗口的最终分辨率。

---

# 九、CloudKit 跨设备同步

## 9.1 同步范围

只同步四类记录：

1. 来源逻辑配置。
2. 用户曲目资产。
3. 歌单。
4. 歌单条目。

不上传：

- 音频和 PCM。
- 扫描索引和 FTS。
- 下载状态。
- 本机整数主键。
- bookmark。
- 密码、Plex Token、Music User Token。
- 本机 DeviceBinding。

Music User Token 具有设备授权边界，由本机 MusicKit 管理。[developer.apple.com](https://developer.apple.com/videos/play/wwdc2022/10148/?utm_source=chatgpt.com)

新设备通过已同步来源卡片重新授权，绑定已有 `sourceUUID`。

## 9.2 到达顺序不依赖本机索引

`playlist_item` 的 Cloud DTO 必须同时携带：

- `playlistUUID`。
- `userAssetUUID`。
- 完整 `SourceItemRef`。
- 展示快照。
- 位置与字段版本。

仅有 `userAssetUUID` 无法反推出完整引用。

接收方据此创建未绑定的 `user_asset` 和必要的歌单占位；占位创建本身不产生待上传用户编辑。后到记录按版本合并。

## 9.3 可靠登记

本地用户操作在一个事务中同时更新：

- 用户数据。
- `cloud_record_state.local_revision`。

提交后向 CKSyncEngine 登记待发送变化。重启时通过 dirty 记录补登记，覆盖“SQL 已提交、CK 尚未登记就退出”的窗口。

保存：

- CKRecord system fields/change tag。
- CKSyncEngine serialization。
- 已发送和已确认版本。

上传成功只能确认实际发送版本，不能清除发送期间产生的新修改。CKSyncEngine 仍要求应用处理业务冲突和状态持久化。[developer.apple.com](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5.md?utm_source=chatgpt.com)

## 9.4 冲突策略

首版不实现完整序列 CRDT，采用明确规则：

- 字段版本使用持久化逻辑计数器与 device UUID。
- 标题、艺人覆盖、收藏、评分分别合并。
- 不同条目并发添加全部保留。
- 同一条目移动采用确定性仲裁。
- 相同位置键按条目 UUID 排序。
- 删除保留墓碑，旧移动不能复活条目。
- 重新加入歌曲生成新的 item UUID。
- 首版不执行未经证明安全的跨设备墓碑自动清理。

iCloud 账号切换时隔离 LibrarySpace，不自动将旧账号数据上传到新账号。

---

# 十、SwiftUI 跨平台体验

## macOS

- 侧边栏、主内容、可选队列/歌词 Inspector。
- 应用内 `Cmd+K` 检索。
- `MenuBarExtra` 迷你播放器。
- 系统媒体键和控制中心支持。
- 多窗口共享播放与资料库服务。

## iPhone

- 紧凑导航。
- 底部 Mini Player。
- 安全区域布局，避免遮挡列表和键盘。
- 播放页、歌词、队列与来源切换。

## iPad

- 自适应 `NavigationSplitView`。
- 大屏下保留资料库上下文。
- 根据窗口宽度选择队列和歌词侧栏。

## 共同要求

- 来源标识与实际音质链路清晰。
- 未知元数据不阻塞播放。
- 没有波形时仍有完整进度控制。
- Dynamic Type、VoiceOver、键盘焦点。
- Reduce Motion 与对比度支持。
- 封面动态背景不在滚动列表中反复计算。
- iOS 正确处理音频中断、耳机拔出和恢复资格。

CarPlay 和 WidgetKit 预留 `LibraryQuery`、`PlaybackCommand`、轻量快照接口，不提前创建第二个数据库 writer 或播放器。

---

# 十一、实施里程碑

## 11.1 M0–M4

| 阶段 | 主要交付 | 出口条件 |
|---|---|---|
| **M0：可行性验证** | 四个最小实验、样本、设备与来源行为矩阵 | 关键未知均有支持、降级或范围调整结论 |
| **M1：内部 MVP** | GRDB、Local/WebDAV、Native 播放与缓存、基础双平台 UI、搜索 | 断网可启动；扫描中断不丢数据；播放和取消闭环 |
| **M2：四源 Beta** | Plex、Apple Music、混合队列、系统控制、EQ/响度 | 四源可用；跨引擎失败可恢复；能力声明符合实测 |
| **M3：同步 Beta** | CloudKit 用户资产、重新授权、占位、冲突处理 | 两设备离线编辑收敛；删除不复活；重启不漏修改 |
| **M4：v1.0 发布** | 歌词、封面、可用波形、性能、能耗、可访问性、迁移与发布检查 | 已声明的系统和来源矩阵通过 |

CloudKit 不等到 M3 才首次实现：M0 跑最小实验，M1 开始就按正式身份和 dirty 事务写数据。

## 11.2 四个 M0 Spike

| Spike | 验证内容 | 决定 |
|---|---|---|
| **双引擎与系统控制** | Local → AM 两首 → Local；前台、后台、锁屏、耳机、暂停、中断 | NowPlaying 交接与系统命令支持矩阵 |
| **Native 连续解码** | 系统文件链、Opus、trim、Seek/SRC 坐标、短尾块、取消 | FLAC 后备需求、PlayerNode 排程能力 |
| **WebDAV/Plex 实战** | 路径扫描、Range、跨 host、版本变化、大封面、Plex HTTP 转码与新会话 Seek | 远端解析支持范围、缓存正确性、PMS 兼容基线 |
| **最小跨端同步** | 未解析条目、来源重新授权、离线编辑、删除、杀进程窗口 | 用户资产身份和同步恢复契约 |

**M0 完成不等于所有平台限制消失。**完成意味着每个关键未知都有可复现证据，并对应明确的产品行为。

## 11.3 v1.5 候选

根据真实需求选择：

- 可靠 Plex 播放事件与写回。
- 用户确认的跨来源等价映射同步。
- 更丰富的专辑/艺人关系。
- 完整缓存后的按需波形和响度分析。
- CarPlay、WidgetKit。
- OpenSubsonic 或更多编码格式。

S3 不进入当前承诺版本计划。

---

# 十二、性能目标、风险与验证状态

## 12.1 初始性能目标

以下是工程目标，尚未作为实测成绩：

| 指标 | 初始目标 |
|---|---|
| 5 万首已有索引、断网启动到首屏可交互 | p95 ≤ 1.5 秒 |
| 常用 FTS SQL | p95 ≤ 50 ms |
| 搜索端到端 | 建议 ≤ 150 ms，限制返回数量 |
| 缓存命中 Seek | 初始目标 p95 ≤ 150 ms |
| 满足条件的 Native 接缝 | 无额外插入或丢失帧 |
| 旧 generation 导致新播放或重复推进 | 固定操作脚本中为 0 |
| 阻塞读取取消唤醒 | 控制测试初始目标 ≤ 250 ms |
| Native 常规内存 | 先以约 150 MiB 为优化预算，记录峰值和长期趋势 |
| 远程首播与 Seek | 按固定网络、来源、缓存状态分别记录，不承诺统一秒开 |

## 12.2 最需要守住的风险

| 风险 | 固定处理方式 |
|---|---|
| MusicKit 与 Native 抢系统控制 | 单发布者、只移除自有 targets、行为矩阵 |
| 提前 prepareToPlay 打断 Native | 交接后调用 |
| 将转码流当随机访问文件 | 两种 Native 输入适配器 |
| 错误 trim/Seek/时间坐标 | 解码与排程分开验证、逐段时间映射 |
| 大封面突破嗅探预算 | TagLib 与远端有限解析器分工 |
| 稀疏缓存有洞或混版本 | revision + representation + 覆盖表 |
| 扫描失败清空曲库 | scope 世代、完整成功后才清扫 |
| CloudKit 漏登记或误确认 | dirty 同事务、确认具体发送版本 |
| 删除被旧设备复活 | 墓碑和字段版本 |
| 新设备登录后产生重复来源 | 绑定已有 sourceUUID |
| 后台搜索任务覆盖新编辑 | UUID、metadataVersion、analyzerVersion 校验 |
| 封面内存峰值 | ImageIO 下采样、像素档位、并发与缓存预算 |

## 12.3 本次已验证的部分

完整迁移已在当前环境的 **SQLite 3.53.1** 执行，以下检查通过：

- 来源索引清理后用户歌单仍保留。
- 未扫描、未知来源的用户引用可以存在。
- 错误来源绑定被拒绝。
- 歌单支持重复歌曲和相同位置键。
- 来源身份、当前内容版本约束有效。
- 缓存有洞或重叠时不能标记完整。
- 完成后的缓存 manifest 和长度受到保护。
- FTS 增改删、中文单字、双字、拼音与首字母检索有效。
- 旧后台任务不能确认新元数据。
- 旧上传回执不清除新修改。
- 数据库、外键与 FTS 完整性检查通过。

详细记录见 VALIDATION.md[VALIDATION.md](sandbox:/workspace/scratch/d11e72033e61/unified-music-design-v1/VALIDATION.md)。

**下一步按 M0 清单建立最小工程。**M0 之后依据实际结果回填能力矩阵、PMS/文件格式兼容范围和局部适配选择；已经确定的数据身份、用户资产独立性、缓存版本和队列权威继续保持稳定。