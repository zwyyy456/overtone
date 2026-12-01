# 本次设计交付的验证记录

日期：2026-11-30。

## 已完成

- 完整参考迁移在当前环境 SQLite 3.53.1 成功执行，WAL 与外键开启。
- 17 张普通表与 1 张 FTS5 虚拟表；不包含 SQLite/FTS 内部影子表。
- `verify_schema.py` 的 12 组检查通过；每组允许覆盖多个相关断言。
- `PRAGMA integrity_check`、`foreign_key_check`、FTS external-content integrity check 通过。
- 文档中的核心对象、命名与参考 SQL 已核对。
- Swift SourceKind 的持久化 raw value 与 SQL enum 对齐。
- CloudKit item DTO 必须携带完整 SourceItemRef 的到达顺序契约已补齐。
- 同批次预加载错误携带 entryID，避免误停当前曲。

## SQL 检查覆盖

1. 清理来源索引后歌单及用户引用保留，本机绑定变为 NULL。
2. 将引用绑定到另一来源对象被拒绝。
3. 来源配置与扫描未到时可保存未解析引用。
4. 歌单允许重复歌曲及相同位置键。
5. 来源对象三元身份唯一。
6. 每种播放表示仅一个当前内容版本。
7. 每个 scope 一个活动扫描；失败状态不自动执行破坏性清扫。
8. 缓存有洞/重叠时不接受 ready，完整覆盖后接受；完成后的 manifest 与长度受到保护。
9. 不能直接插入 ready 缓存绕过区间验证。
10. FTS 增改删、汉字单字、相邻双字、拼音与首字母查询。
11. 版本不匹配的后台搜索工作不能确认新元数据。
12. 旧上传回执不清除后续本地编辑。

## 未完成且没有宣称完成

当前环境没有 Swift 编译器与 Apple SDK。没有运行 Swift 接口编译、GRDB 在最低 Apple OS 上的 migration、音频引擎、真实 NAS/Alist/PMS、双设备 CloudKit 或性能目标。

SQL 检查不证明真实文件已经落盘、音频 Gapless 或 CloudKit 冲突合并正确；它只验证参考 DDL 与部分事务约束。上述真实系统行为按 `M0_ACCEPTANCE.md` 执行。

## 复现

在含 SQLite FTS5/JSON 能力的 Python 3 环境中：

```bash
python3 verify_schema.py
```

脚本在临时数据库中运行，覆盖 `validation.json`，不访问任何账户、音乐服务器或用户音乐文件。
