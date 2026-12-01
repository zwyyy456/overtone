# 混合播放与系统媒体控制验收

本地自动化使用合成音频和队列条目。MusicKit 的实际声音、系统媒体命令和跨源交接仍需有 Apple Music 授权的设备。以下用例对应设计交付的 `M0_ACCEPTANCE.md`。

| 用例 | 当前证据 | 待设备验证 |
|---|---|---|
| P01、P04、P05 顺序播放 | 本地测试覆盖重复条目的全局队列排序。同一歌曲每次入队都有独立标识；MusicKit 映射使用系统条目 ID。 | 前台播放 Native A → Apple Music B/C → Native D，再以同一歌曲替换 B/C。核对声音、游标、片段末尾状态和实际续播结果。 |
| P02、P08 准备与取消 | Native 先停止，MusicKit 才准备播放。每次交接取消旧任务，并在准备和播放之间检查取消与暂停意图。 | Native 播放时检索 Apple Music，确认声音持续。切源准备时先暂停再跳曲，确认旧曲未发声。 |
| P03、P06、P07 媒体命令 | 应用内上一首与下一首使用全局队列。Native 撤销自身的远程命令监听后，MusicKit 接管该片段。 | 分别记录应用按钮、iOS 锁屏和耳机、macOS 控制中心和媒体键在片段内及跨源边界的结果。 |
| P09、P10 中断与失败 | 本地测试覆盖 Native 暂停后唤醒恢复。播放失败保留队列，用户可以重新连接来源后再试。 | 实测来电、耳机拔出、路由切换、撤销授权、曲目下架与断网。 |
| P11、P12 队列范围 | 本地测试覆盖以条目标识为游标、最多七首后继、碰到 Native 即结束。代码检查系统条目是否有应用映射。 | 播放超过八首的连续片段，边播边切换随机和单曲循环，确认补充、映射和系统实际播出顺序。 |

系统媒体命令的跨源行为暂未确认。跨源选曲使用应用内的上一首、下一首或队列。MusicKit 暂停时保留当前条目；自然交接依据停止状态和片段末尾的播放进度。

Apple 将队列条目 ID 定义为该条目的唯一标识，并注明 `prepareToPlay()` 会中断活跃的 nonmixable 音频会话。 [MusicPlayer.Queue.Entry](https://developer.apple.com/documentation/musickit/musicplayer/queue/entry) · [prepareToPlay()](https://developer.apple.com/documentation/musickit/musicplayer/preparetoplay())
