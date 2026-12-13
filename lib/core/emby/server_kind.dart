enum ServerKind {
  emby('Emby'),
  jellyfin('Jellyfin'),
  fnos('飞牛影视'),
  // 只在登录页的选择行出现，永不落盘（signInMusic 走音乐自己的配置）。
  music('飞牛音乐');

  const ServerKind(this.label);

  final String label;

  static ServerKind parse(String? raw) => values.where((k) => k.name == raw).firstOrNull ?? emby;
}
