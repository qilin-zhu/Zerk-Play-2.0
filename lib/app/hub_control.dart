import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import '../core/emby/models/emby_item.dart';
import '../core/fnos/fnos_client.dart';
import '../core/fnos/fnos_item.dart';
import '../core/log/app_log.dart';
import '../playback/fnos_playback.dart';
import '../playback/music/music_player.dart';
import '../playback/playback_bus.dart';
import '../ui/core/navigation.dart';
import '../ui/core/playback_launcher.dart';
import '../ui/pages/voice_search_page.dart';
import 'app_services.dart';
import 'continue_match.dart';
import 'hub_link.dart';
import 'remote_nav.dart';
import 'voice_intent.dart';
import 'voice_search.dart';

/// 小爱语音控制的客户端一半。
///
/// 它不停地向 hub 长轮询「有没有要执行的指令」，同时隔几秒上报一次在放什么。
/// 之所以让客户端主动出网：电视在客厅 NAT 后面，NAS 连不进去。
///
/// 指令只有十来个，全部落到 [PlaybackBus]；唯一需要应用外壳的是「搜索并播放」，
/// 走 [_search] —— 那一步要用 navigator 的 context 才能起播。
final class HubControl {
  HubControl._();

  static final HubControl instance = HubControl._();

  static const _pollWait = 25;

  /// 控制台里那行灰字要显示「windows 2.10.42」——版本号随每次轮询 / 上报
  /// 带上去，升级客户端后不用重新输同步码，Hub 那边就会自己更新。
  static String get _version => AppLog.appVersion.split('+').first;

  bool _running = false;
  Timer? _reportTimer;
  int _failures = 0;

  bool get running => _running;

  /// 最近一次指令的说明，设置页用来确认链路通不通。
  static final ValueNotifier<String> lastEvent = ValueNotifier<String>('');

  void start() {
    if (_running) return;
    _running = true;
    unawaited(_loop());
    _reportTimer ??= Timer.periodic(const Duration(seconds: 4), (_) => unawaited(_report()));
    debugPrint('[hub] control: started');
  }

  void stop() {
    _running = false;
    _reportTimer?.cancel();
    _reportTimer = null;
  }

  /// hub 换码 / 退出登录后重启轮询，避免拿着旧 token 一直 401。
  void restart() {
    stop();
    _failures = 0;
    start();
  }

  Uri? _endpoint(String suffix, [Map<String, String>? query]) {
    final base = HubLink.base;
    if (base == null) return null;
    var path = base.path;
    while (path.endsWith('/')) {
      path = path.substring(0, path.length - 1);
    }
    return base.replace(path: '$path$suffix', queryParameters: query, fragment: null);
  }

  Future<void> _loop() async {
    while (_running) {
      final uri = _endpoint('/api/app/control/poll', {'wait': '$_pollWait', 'version': _version});
      final token = HubLink.controlToken;
      if (uri == null || token == null) {
        await Future<void>.delayed(const Duration(seconds: 10));
        continue;
      }
      try {
        final res = await http
            .get(uri, headers: {'X-Hub-Token': token, 'accept': 'application/json'})
            .timeout(const Duration(seconds: _pollWait + 20));
        if (res.statusCode == 401) {
          // 令牌失效：重新兑换一次同步码就能拿到新的，失败就别刷屏。
          AppLog.write('[hub] control: token rejected, re-linking');
          _failures = 0;
          await Future<void>.delayed(const Duration(seconds: 15));
          unawaited(HubLink.refresh().catchError((Object e) {
            debugPrint('[hub] control: re-link failed: $e');
            return null;
          }));
          continue;
        }
        if (res.statusCode != 200) {
          await _backoff();
          continue;
        }
        _failures = 0;
        final body = jsonDecode(utf8.decode(res.bodyBytes));
        final cmd = body is Map ? body['cmd'] : null;
        if (cmd is Map) {
          await _exec(cmd);
        }
      } catch (e) {
        await _backoff();
      }
    }
  }

  Future<void> _backoff() async {
    _failures = (_failures + 1).clamp(0, 5);
    final wait = [2, 3, 5, 10, 20, 30][_failures];
    await Future<void>.delayed(Duration(seconds: wait));
  }

  Future<void> _exec(Map cmd) async {
    final action = '${cmd['action'] ?? ''}';
    final arg = '${cmd['arg'] ?? ''}';
    var ok = false;
    String? note;
    try {
      switch (action) {
        case 'pause':
          ok = PlaybackBus.pause();
        case 'resume':
          // hub 可能把「继续播放 玫瑰战争」整句原样塞进 arg：带内容就按
          // 继续观看列表去挑，空 arg 才是恢复当前这一条。
          ok = arg.trim().isEmpty ? PlaybackBus.resume() : await _continueWatching(arg);
        case 'toggle':
          ok = PlaybackBus.toggle();
        case 'stop':
          ok = PlaybackBus.stop();
        case 'next':
          ok = PlaybackBus.next();
        case 'prev':
          ok = PlaybackBus.previous();
        case 'forward':
          ok = PlaybackBus.seekBy(Duration(seconds: int.tryParse(arg) ?? 30));
        case 'back':
          ok = PlaybackBus.seekBy(Duration(seconds: -(int.tryParse(arg) ?? 10)));
        case 'seek':
          ok = PlaybackBus.seekTo(Duration(seconds: int.tryParse(arg) ?? 0));
        case 'volume':
          ok = _volume(arg);
        case 'status':
          ok = PlaybackBus.active;
        case 'search':
        case 'play':
          ok = await _searchOrPlay(arg);
        case 'continue':
          ok = await _continueWatching(arg);
        case 'music':
          ok = await _playMusic();
        case 'nav':
          ok = _nav(arg);
        default:
          note = '不认识的指令 $action';
      }
    } catch (e) {
      note = '$e';
      AppLog.write('[hub] control: $action failed: $e');
    }
    // 搜索 / 播放会在执行过程中写下更具体的说明（「找到 12 条」「没搜到 x」），
    // 别再被这里的通用文案盖掉。
    final detailed = action == 'search' ||
        action == 'play' ||
        action == 'continue' ||
        action == 'music' ||
        (action == 'resume' && arg.trim().isNotEmpty);
    final text = note ??
        (ok
            ? (detailed && lastEvent.value.isNotEmpty
                ? lastEvent.value
                : '已执行 $action${arg.isEmpty ? '' : ' $arg'}')
            : '当前没有在播放，$action 无效');
    lastEvent.value = text;
    AppLog.write('[hub] control: $text');
    unawaited(_report());
  }

  /// 诊断页用：把一句打字的话当成语音指令执行，返回给用户看的说明。
  ///
  /// 和真实语音走同一个 [_exec]，区别只在于语义解析：真实链路是小爱把话
  /// 拆成 action / arg 再经 hub 下发，这里由 [parseVoiceIntent] 在本地拆。
  Future<String> simulate(String text) async {
    final intent = parseVoiceIntent(text);
    if (intent == null) {
      lastEvent.value = '没听懂：$text';
      AppLog.write('[hub] control: simulate "$text" -> no intent');
      return lastEvent.value;
    }
    AppLog.write('[hub] control: simulate "$text" -> $intent');
    await _exec(<String, Object?>{'action': intent.action, 'arg': intent.arg});
    return lastEvent.value;
  }

  /// 控制台遥控器页的方向 / 确定 / 返回 / 主页。
  ///
  /// 前三个都合成成真按键（见 `RemoteNav.tap`），和手指按键盘走同一条路。
  bool _nav(String arg) {
    switch (arg) {
      case 'up':
        return RemoteNav.tap(RemoteKey.up);
      case 'down':
        return RemoteNav.tap(RemoteKey.down);
      case 'left':
        return RemoteNav.tap(RemoteKey.left);
      case 'right':
        return RemoteNav.tap(RemoteKey.right);
      case 'ok':
        return RemoteNav.tap(RemoteKey.ok);
      case 'back':
        return RemoteNav.tap(RemoteKey.back);
      case 'home':
        RemoteNav.home();
        return true;
    }
    return false;
  }

  bool _volume(String arg) {    final s = PlaybackBus.current.value;
    if (s == null) return false;
    final v = arg.startsWith('+') || arg.startsWith('-')
        ? s.volume + (int.tryParse(arg) ?? 0)
        : (int.tryParse(arg) ?? s.volume.toInt());
    return PlaybackBus.setVolume(v.toDouble());
  }

  /// 搜索片名并开播。这条路必须用 navigator 的 context 才能起播放页，
  /// 所以放在客户端做而不是 hub 直接下发一个播放 URL。
  ///
  /// arg 有两种：序号（`#3` / `第三个` / `3`）表示「播放上一次结果里的第 3
  /// 个」，其余当作片名去搜。搜索结果不直接播，而是摆到独立的语音搜索界面
  /// 上——用户看得见编号，才能接着说「播放第几个」。
  Future<bool> _searchOrPlay(String raw) async {
    final q = raw.trim();
    if (q.isEmpty) return false;
    final ctx = DoubleBack.navigator?.currentContext;
    if (ctx == null || !ctx.mounted) {
      lastEvent.value = '界面还没准备好，稍后再试';
      return false;
    }

    final session = VoiceSearchSession.instance;
    final index = indexFrom(q);
    if (index != null && session.hits.isNotEmpty) {
      final hit = session.byIndex(index);
      if (hit == null) {
        lastEvent.value = '只有 ${session.hits.length} 个结果，没有第 $index 个';
        return false;
      }
      return _play(ctx, hit.item);
    }

    final services = AppServicesScope.read(ctx);
    await session.run(services.catalog, q);
    if (session.hits.isEmpty) {
      lastEvent.value = '没搜到「$q」';
      return false;
    }
    if (!ctx.mounted) {
      lastEvent.value = '界面已切换，放弃这次搜索';
      return false;
    }
    lastEvent.value = '找到 ${session.hits.length} 条，说「播放第几个」';
    unawaited(VoiceSearchPage.open(ctx));
    // 只有一条命中的时候没有可选编号，直接播掉，省一句。
    if (session.hits.length == 1) return _play(ctx, session.hits.first.item);
    return true;
  }

  /// 语音「播放音乐」：切到飞牛音乐模式 → 首页等它就绪 → 调 roam-start
  /// 让播放器开漫游，最后把歌曲播放页推到最上面。
  ///
  /// 和 [_play] 一样要等视频先退干净：视频播放页压在栈上时漫游起的歌
  /// 会被 `TrailerPlayer.stopAll()` 压掉（见 [MusicPlayer] 文件头）。
  Future<bool> _playMusic() async {
    final nav = DoubleBack.navigator;
    final ctx = nav?.currentContext;
    if (nav == null || ctx == null || !ctx.mounted) {
      lastEvent.value = '界面还没准备好，稍后再试';
      return false;
    }
    final services = AppServicesScope.read(ctx);
    final api = services.music;
    if (api == null || !services.musicSignedIn) {
      lastEvent.value = '还没有登录飞牛音乐，先在设置里配好音乐服务器';
      return false;
    }
    if (playbackActive) {
      PlaybackBus.stop();
      for (var i = 0; i < 24 && playbackActive; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    if (playbackActive) {
      lastEvent.value = '上一个播放还没退出，稍后再试';
      return false;
    }
    // 视频停了，音乐内核可能还在：先清掉，免得第一首歌的音频和视频收尾打架。
    await MusicPlayer.instance.clear();

    RemoteNav.openMusic();
    // 等外壳真的切到音乐模式，而不是按「大概切好了」猜。
    var modeReady = false;
    var home = services.musicHome;
    for (var i = 0; i < 40 && !(modeReady && home != null); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      modeReady = RemoteNav.musicModeNotifier.value == true;
      home = services.musicHome;
    }
    if (!modeReady) {
      lastEvent.value = '没切到飞牛音乐界面，稍后再试';
      return false;
    }
    if (home == null) {
      lastEvent.value = '飞牛音乐首页没有就绪，稍后再试';
      return false;
    }
    // 首页那个「漫游」入口和用户点按钮是同一条路：roam-start → startRoam
    // （后续 roam-next 自动续播）→ 把播放页推上来。用鸭子类型调，避免
    // hub_control ↔ ui 相互 import。
    final dynamic page = home;
    final bool started;
    try {
      started = await page.playRoam() as bool;
    } catch (e) {
      AppLog.write('[hub] control: music playRoam failed: $e');
      lastEvent.value = '漫游没能开始：${_short(e)}';
      return false;
    }
    if (!started) {
      lastEvent.value = '漫游没能开始（音乐服务器没返回可播的歌曲）';
      return false;
    }
    lastEvent.value = '正在漫游播放 ${MusicPlayer.instance.current?.title ?? '音乐'}';
    return true;
  }

  Future<bool> _play(BuildContext ctx, EmbyItem item) async {
    // 已经在放别的：先退出来，playItem 遇到正在播放会直接返回。
    if (playbackActive) {
      PlaybackBus.stop();
      for (var i = 0; i < 24 && playbackActive; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    if (playbackActive) {
      lastEvent.value = '上一个播放还没退出，稍后再试';
      return false;
    }
    if (!ctx.mounted) {
      lastEvent.value = '界面已切换，放弃这次播放';
      return false;
    }
    lastEvent.value = '播放 ${item.name}';
    unawaited(playItem(ctx, item).catchError((Object e) {
      AppLog.write('[hub] control: play "${item.name}" failed: $e');
      return null;
    }));
    // 给播放页一点时间把 PlaybackBus 挂起来，状态上报才准。
    for (var i = 0; i < 40 && !PlaybackBus.active; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    return PlaybackBus.active;
  }

  /// 「继续播放 玫瑰战争」/「继续播放 第三个」：从**继续观看**那一行里挑一条。
  ///
  /// 顺序就用列表本身的顺序 —— 它就是首页那一行从左到右的顺序，编号才是用户
  /// 眼睛看到的编号。飞牛会话走 `play/list`，Emby/Jellyfin 走 Resume + NextUp，
  /// 两条线的列表顺序都与各自首页一致。
  Future<bool> _continueWatching(String raw) async {
    final q = raw.trim();
    // 没有内容就是「恢复当前播放」，和按键行为一致。
    if (q.isEmpty) return PlaybackBus.resume();
    final ctx = DoubleBack.navigator?.currentContext;
    if (ctx == null || !ctx.mounted) {
      lastEvent.value = '界面还没准备好，稍后再试';
      return false;
    }
    final services = AppServicesScope.read(ctx);
    final index = indexFrom(q);
    final fnos = services.janus.fnos;
    final ok = fnos != null
        ? await _continueFnos(ctx, fnos, q, index)
        : await _continueEmby(ctx, services, q, index);
    if (ok) return true;
    // 序号越界就是越界，别退化成「搜索『第一个』」。
    if (index != null) return false;
    // 说的剧名不在继续观看里（没看过、或者刚被清掉）：按片名搜一次，
    // 用户说「继续播放玫瑰战争」的意图就是「放这部剧」，不是听一句「没有」。
    AppLog.write('[hub] control: continue "$q" 未命中，改为搜索');
    final fallback = lastEvent.value;
    final found = await _searchOrPlay(q);
    if (!found && lastEvent.value.isEmpty) lastEvent.value = fallback;
    return found;
  }

  Future<bool> _continueEmby(BuildContext ctx, AppServices services, String q, int? index) async {
    final List<EmbyItem> list;
    try {
      list = await services.catalog.continueWatching();
    } catch (e) {
      lastEvent.value = '读不到继续观看列表：${_short(e)}';
      AppLog.write('[hub] control: continue list failed: $e');
      return false;
    }
    if (list.isEmpty) {
      lastEvent.value = '继续观看是空的';
      return false;
    }
    int rank;
    if (index != null) {
      if (index < 1 || index > list.length) {
        lastEvent.value = '继续观看只有 ${list.length} 个，没有第 $index 个';
        return false;
      }
      rank = index;
    } else {
      final hit = _matchContinue(
        [
          for (final i in list)
            [if (i.seriesName?.isNotEmpty ?? false) i.seriesName!, i.name],
        ],
        q,
      );
      if (hit == null) {
        lastEvent.value = '继续观看里没有「$q」';
        return false;
      }
      rank = hit;
    }
    final item = list[rank - 1];
    if (!ctx.mounted) {
      lastEvent.value = '界面已切换，放弃这次播放';
      return false;
    }
    final label = item.isEpisode && (item.seriesName?.isNotEmpty ?? false)
        ? '${item.seriesName} · ${item.name}'
        : item.name;
    // 说的就是正在放的那条：续播，别停掉重来。
    final now = PlaybackBus.current.value;
    if (now != null && now.id == item.id) {
      lastEvent.value = '已经在放继续观看第 $rank 个（$label），接着放';
      return PlaybackBus.resume();
    }
    final ok = await _play(ctx, item);
    if (ok) lastEvent.value = '继续观看第 $rank 个：$label';
    return ok;
  }

  Future<bool> _continueFnos(BuildContext ctx, FnosClient client, String q, int? index) async {
    final List<FnOsItem> list;
    try {
      final raw = await client.playList();
      list = [
        for (final e in (raw is List ? raw : const []))
          if (e is Map) FnOsItem.from(e),
      ].where((i) => i.isResumable).toList();
    } catch (e) {
      lastEvent.value = '读不到继续观看列表：${_short(e)}';
      AppLog.write('[hub] control: fnos play/list failed: $e');
      return false;
    }
    if (list.isEmpty) {
      lastEvent.value = '继续观看是空的';
      return false;
    }
    int rank;
    if (index != null) {
      if (index < 1 || index > list.length) {
        lastEvent.value = '继续观看只有 ${list.length} 个，没有第 $index 个';
        return false;
      }
      rank = index;
    } else {
      final hit = _matchContinue(
        [
          for (final i in list)
            [if (i.tvTitle.isNotEmpty) i.tvTitle, i.title],
        ],
        q,
      );
      if (hit == null) {
        lastEvent.value = '继续观看里没有「$q」';
        return false;
      }
      rank = hit;
    }
    final item = list[rank - 1];
    if (!ctx.mounted) {
      lastEvent.value = '界面已切换，放弃这次播放';
      return false;
    }
    lastEvent.value = '继续观看第 $rank 个：${item.displayTitle}';
    unawaited(playFnOs(ctx, item).catchError((Object e) {
      AppLog.write('[hub] control: fnos continue "${item.displayTitle}" failed: $e');
    }));
    return true;
  }

  /// 片名比对：返回 1-based 的名次，规则见 [matchContinue]。
  int? _matchContinue(List<List<String>> names, String q) => matchContinue(names, q);

  static String _short(Object e) {
    final s = '$e';
    return s.length > 90 ? '${s.substring(0, 90)}…' : s;
  }

  Future<void> _report() async {
    final uri = _endpoint('/api/app/control/state');
    final token = HubLink.controlToken;
    if (uri == null || token == null) return;
    final snap = PlaybackBus.current.value;
    final body = <String, Object?>{
      'token': token,
      'version': _version,
      if (snap != null) ...snap.toJson() else 'playing': false,
    };
    try {
      await http
          .post(uri, headers: {'content-type': 'application/json'}, body: jsonEncode(body))
          .timeout(const Duration(seconds: 8));
    } catch (_) {
      // 上报失败不影响播放，下一轮再来。
    }
  }
}
