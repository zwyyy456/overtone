# Overtone 开发指南

Overtone 是以本地曲库为中心的多音源播放器，支持本地文件、WebDAV、Plex 和 Apple Music。应用使用 Swift 6 和 SwiftUI，支持 iOS/iPadOS 18+ 与 macOS 15+。曲库存储使用 GRDB/SQLite，跨设备同步使用 CloudKit 的 `CKSyncEngine`。

## 按改动查文档

| 改动范围 | 对应章节 |
| --- | --- |
| 产品定位、首版支持的音源与能力 | [§1.2 首版能力边界](docs/design-v1/ARCHITECTURE.md#12-v10-能力边界) |
| 模块职责、跨窗口共享播放器、View 与音源的边界 | [§2.2 模块职责](docs/design-v1/ARCHITECTURE.md#22-模块职责)、[§2.3 Swift 6 并发边界](docs/design-v1/ARCHITECTURE.md#23-swift-6-并发边界) |
| 曲目身份、音源接口、曲库表结构与用户数据 | [§3 领域模型与多音源协议](docs/design-v1/ARCHITECTURE.md#三领域模型与多音源协议)、[§4 SQLite 核心设计](docs/design-v1/ARCHITECTURE.md#四sqlite-核心设计) |
| 播放队列、Native 与 MusicKit 切换、系统媒体控制 | [§5 双播放引擎与状态机](docs/design-v1/ARCHITECTURE.md#五双播放引擎与状态机)、[§6 MusicKit 与 NowPlaying 控制权](docs/design-v1/ARCHITECTURE.md#六musickit-与-nowplaying-控制权) |
| 音源扫描、远端读取、缓存、歌词与封面补全 | [§7 扫描、WebDAV、缓存与刮削](docs/design-v1/ARCHITECTURE.md#七扫描webdav缓存与刮削) |
| 搜索索引、响度、波形、封面派生 | [§8 中文搜索、响度、波形与封面](docs/design-v1/ARCHITECTURE.md#八中文搜索响度波形与封面) |
| CloudKit 同步范围、变更登记与冲突处理 | [§9 CloudKit 跨设备同步](docs/design-v1/ARCHITECTURE.md#九cloudkit-跨设备同步) |
| SwiftUI 导航、播放器布局、键盘与无障碍 | §10 的 [macOS](docs/design-v1/ARCHITECTURE.md#macos)、[iPhone](docs/design-v1/ARCHITECTURE.md#iphone)、[iPad](docs/design-v1/ARCHITECTURE.md#ipad) 和[共同要求](docs/design-v1/ARCHITECTURE.md#共同要求) |
| 构建、单元测试、专项验证与真机验收 | [开发与验证入口](docs/development.md) |

设计文档中的里程碑和初始性能目标描述计划。核对实现进度时，以当前代码及对应专项记录中的实测范围为准。
