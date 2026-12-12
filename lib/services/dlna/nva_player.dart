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

  /// 真实播放状态：本机（投屏页面）暂停时为 true。接收端拿它对齐手机端
  /// 的播放状态——本机操作不经过接收端的指令入口，只能从播放器反查。
  bool get paused;

  /// 还有没有投屏会话在（用户按返回 / 播放器出错后为 false）。
  bool get hasSession;

  /// 本机操作（页面按钮/键盘/进度条）改变状态或进度后的回调。接收端挂上它，
  /// 把暂停/继续/跳转立刻回报给手机，不等 1 秒的同步 tick。接收端自己调
  /// pause/resume/seek 也会触发，由接收端按「状态是否真的变了」去重。
  void Function()? onLocalAction;
}
