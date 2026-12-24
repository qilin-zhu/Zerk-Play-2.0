# 第三方组件

## MiPlay SDK（小米妙播接收）

- 路径：`third_party/miplay_sdk`、`third_party/if_addrs`
- 来源：[rosienosiesie/FusionPlay-Android](https://github.com/rosienosiesie/FusionPlay-Android)
  （提交 `b43fe1130c3fdb233dcb41c2da174b858eb44cc2`）
- 许可证：AGPL-3.0-only（见各自目录下的 `LICENSE`）
- 用途：Zerk Play 的「小米妙播」音频投屏接收（发现、控制、媒体接收、解码与声卡输出）。
- 本地修改：
  1. `miplay_sdk/Cargo.toml`：`if-addrs` 路径改为 `../if_addrs`。
  2. `miplay_sdk/src/protocol.rs`：`media_info` 事件附带 `mLrc` 歌词字段并补充单测。
  3. `miplay_sdk/src/protocol.rs`：清洗 `media_info` 的歌手字段——部分音乐 App 会把当前歌词行或整段 LRC 写进歌手字段；识别为歌词时清空 `artist`（整段 LRC 改放到 `lyrics`），派生 `track_id` 时也忽略被占用的歌手，避免把歌词行变化当成换歌而反复搜索。补充单测。

> AGPL-3.0 具有网络分发传染性：若在本项目中分发包含上述组件的可执行文件，
> 需要遵守 AGPL-3.0 的源码提供义务。若需保持整个应用仅为 GPL-3.0，应移除或
> 以独立进程/独立许可证方式替换该组件。

## openairplay1 / openairplay2（AirPlay 1 / AirPlay 2 接收）

- 路径：`third_party/openairplay1`（0.3.0）、`third_party/openairplay2`（0.5.0）
- 来源：crates.io 发布的 `openairplay1` / `openairplay2`（st3fan）
- 许可证：MIT（见各自目录下的 `LICENSE`、`NOTICE.md`）
- 用途：Zerk Play 的 AirPlay 1 / AirPlay 2 音频投屏接收。
- 本地修改：
  1. 两库的 `server::handle_connection` 改为 `pub`，openairplay1 额外导出 `SessionSlot`，供统一端口按请求首行把连接分派给 AirPlay 1 或 AirPlay 2 处理器（真实 iPad 经 `_raop._tcp` 5000 端口发起 AirPlay 2 握手）。
  2. `openairplay2` 的 `Identity` 增加 `Clone`；新增 `realtime` 模块，支持 SETUP `type=96` 的实时音频（ChaCha20-Poly1305 解密 + ALAC 解码 + 写入播放队列）；`FLUSH` 方法返回 200 并清空队列。
  3. 补全 `tests/data` golden 数据与 dev-dependencies，便于 `cargo test`。
