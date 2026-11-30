# CloudKit 真机验收

在 Xcode 为应用目标启用 iCloud 的 CloudKit 服务和 Push Notifications，选择团队已注册的 CloudKit 容器，并把同一容器标识填入应用目标的 `OVERTONE_CLOUD_CONTAINER` 构建设置。iOS 应用已声明 `remote-notification` 后台模式。签名后的界面会出现 **Library Space** 菜单。

选 **Open iCloud Library** 后重新打开应用进入当前账号的 LibrarySpace。**Open Local Library** 可返回设备上的原资料库。两个空间各自保留数据库、媒体缓存和设备凭据。初次打开 iCloud 资料库从独立空间开始。

开发环境使用私有记录区 `OvertoneLibrary`。服务端记录类型为 `OvertoneLibraryRecord`，字段为 `payload`（Bytes）和 `revision`（Int64）。真机验收需要同一容器、同一 iCloud 账号的两台已签名设备。

1. A 创来源和歌单，重复加入同一首曲目。B 先看到歌单快照，再通过来源卡片选择 **Connect on This Device**，连接后确认可以播放且来源卡片未重复。
2. 两台设备断网。A 改曲名并新增一个条目，B 改艺人并新增另一个条目。联网后核对两项文字修改和两条新增记录都收敛。
3. A 删除条目，B 在离线时移动该条目。联网后确认条目仍为已删除。
4. 在同步期间继续编辑，结束进程再启动。确认最后一次编辑仍可同步，并检查旧回执未清除它。
5. 切换到另一个 iCloud 账号，重新启动后检查新的 LibrarySpace。切回原账户，确认原资料库和设备绑定仍可访问。
