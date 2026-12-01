# 开发与验证入口

在仓库根目录执行以下命令。应用工程是 `overtone.xcodeproj`，scheme 是 `overtone`。

## 构建

macOS 应用

```sh
xcodebuild -project overtone.xcodeproj -scheme overtone \
  -destination 'platform=macOS' build
```

iPhone 和 iPad 共用 iOS 模拟器构建目标

```sh
xcodebuild -project overtone.xcodeproj -scheme overtone \
  -destination 'generic/platform=iOS Simulator' build
```

## 单元测试

运行 macOS 上的 `overtoneTests` 单测目标

```sh
xcodebuild -project overtone.xcodeproj -scheme overtone \
  -destination 'platform=macOS' \
  -only-testing:overtoneTests test
```

只验证某一项改动时，把过滤条件缩小到对应测试套件，例如 `-only-testing:overtoneTests/LibraryScanTests`。运行 iOS 专属用例时，用 `xcodebuild -project overtone.xcodeproj -scheme overtone -showdestinations` 查看可用模拟器，再将目标改为 `-destination 'platform=iOS Simulator,id=<模拟器 UUID>'`。

## 专项验证

| 改动范围 | 验证入口 |
| --- | --- |
| 混合播放队列、跨音源交接、锁屏和媒体键 | [混合播放与系统媒体控制](mixed-playback-validation.md)列出了本地测试覆盖的行为，以及需要在已获 Apple Music 授权的设备上核对的声音与媒体命令。 |
| Native 解码、采样率转换与曲间衔接 | [音频样本与解码验证](native-audio-validation.md)列出了各格式样本、预期帧数和本地渲染检查。 |
| WebDAV 扫描、Range 读取、离线下载 | [WebDAV 验证](webdav-validation.md)记录了本地服务器上的测试路径和结果。 |
| Plex HTTP MP3 转码 | [Plex 转码验证](plex-transcode-validation.md)记录了服务器请求顺序和应用端播放结果。 |
| SQLite 迁移与完整性 | [资料库迁移验证](storage-validation.md)记录了数据库配置、迁移和完整性检查。 |
| 曲库搜索性能 | [搜索性能记录](search-performance.md)给出了测试数据规模、查询类型和实测时延。 |
| CloudKit 跨设备同步 | [CloudKit 真机验收](cloudkit-validation.md)列出了签名、容器和同一 iCloud 账号下两台设备的前提，以及离线编辑、删除冲突和账号切换用例。 |

配置在线封面查询时，参见 [MusicBrainz 请求的联系方式设置](metadata-lookup.md)。
