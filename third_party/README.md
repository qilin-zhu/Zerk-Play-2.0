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

> AGPL-3.0 具有网络分发传染性：若在本项目中分发包含上述组件的可执行文件，
> 需要遵守 AGPL-3.0 的源码提供义务。若需保持整个应用仅为 GPL-3.0，应移除或
> 以独立进程/独立许可证方式替换该组件。
