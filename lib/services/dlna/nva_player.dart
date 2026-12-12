/// NVA 接收端需要的播放能力。
///
/// 单独抽出来是为了能脱离 mpv 测接收端：握手、指令分发、暂停/继续/退出的
/// 回报，这些逻辑出错的代价是「手机点了没反应」，必须能跑单测。
library;

/// 投屏播放端（`DlnaCast` 实现，测试里用假的）。
abstract interface class NvaPlayer {
  /// 候选地址依次试：B站每条流都给一组 CDN 备用节点，第一个不通就换下一个。
  ///
  /// [headers] 是拉流需要的请求头（B站 CDN 校验 Referer）。
  Future<void> playCandidates(
    List<Uri> videos, {
    List<Uri> audioUrls,
    String? title,
    Map<String, String>? headers,
  });

  Future<void> pause();

  Future<void> resume();

  Future<void> stop();

  Future<void> seek(Duration position);

  Future<void> setVolume(int volume);

  Duration get position;

  Duration get duration;

  /// 还有没有投屏会话在（用户按返回 / 播放器出错后为 false）。
  bool get hasSession;
}
