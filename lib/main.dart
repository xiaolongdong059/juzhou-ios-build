import 'dart:async';
import 'dart:convert';
import 'dart:io' show File, HttpClient, Platform;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

const Color kShellBg = Color(0xFF151618);
const Color kSheetBg = Color(0xFF1F2023);
const Color kAccent = Color(0xFF00A9F5);

const String kAppName = '找剧';

/// 入口域名（按顺序兜底）：主站 → 邀请域名（同平台）→ 同平台白标站
const List<String> kShellDomains = <String>[
  'https://zhaoju5.ai',
  'https://zhaoju6.com',
  'https://baipiaozhe.ai',
];

const String kShellUserAgentSuffix = ' JuZhouShell/1.0';

/// 仅在内部自测包打开：伪造“词元不足”弹窗以验证额度提醒链路
const bool kInjectQuotaTestHook = false;

/// 远程配置源（按顺序兜底）：夸克分享链接等可由服务端/仓库随时改，不必重出包
const List<String> kRemoteConfigUrls = <String>[
  'https://fastly.jsdelivr.net/gh/xiaolongdong059/zhaoju-config@main/config.json',
  'https://cdn.jsdelivr.net/gh/xiaolongdong059/zhaoju-config@main/config.json',
  'https://ghproxy.net/https://raw.githubusercontent.com/xiaolongdong059/zhaoju-config/main/config.json',
  'https://gh-proxy.com/https://raw.githubusercontent.com/xiaolongdong059/zhaoju-config/main/config.json',
  'https://raw.githubusercontent.com/xiaolongdong059/zhaoju-config/main/config.json',
];

/// 本地兜底配置（远程没拉到 / 字段缺失时用）
class AppConfig {
  const AppConfig({
    required this.quarkUrl,
    required this.shareText,
    required this.shareTip,
    required this.quotaTitle,
    required this.quotaDesc,
    required this.quotaPrompt,
  });

  final String quarkUrl;
  final String shareText;
  final String shareTip;
  final String quotaTitle;
  final String quotaDesc;
  final bool quotaPrompt;

  static const AppConfig defaults = AppConfig(
    quarkUrl: 'https://pan.quark.cn/s/8f0bfa564af8',
    shareText: '我在「找剧」看剧，资源都放在夸克网盘了：',
    shareTip: '好友通过分享链接保存资源，\n再填写你的分享码注册，你每天多得官方线路额度',
    quotaTitle: '今日额度已用完',
    quotaDesc: '分享给好友，好友通过链接下载并填写你的分享码，你每天多得官方线路额度',
    quotaPrompt: true,
  );

  static String _str(dynamic v, String fallback) {
    if (v is String) {
      final t = v.trim();
      if (t.isNotEmpty) return t;
    }
    return fallback;
  }

  AppConfig merge(Map<String, dynamic> j) {
    var url = _str(j['quark_url'], quarkUrl);
    // 只接受夸克网盘 https 链接，防止配错把用户带到别的站
    final parsed = Uri.tryParse(url);
    if (parsed == null ||
        parsed.scheme != 'https' ||
        parsed.host != 'pan.quark.cn') {
      url = quarkUrl;
    }
    return AppConfig(
      quarkUrl: url,
      shareText: _str(j['share_text'], shareText),
      shareTip: _str(j['share_tip'], shareTip),
      quotaTitle: _str(j['quota_title'], quotaTitle),
      quotaDesc: _str(j['quota_desc'], quotaDesc),
      quotaPrompt: j['quota_prompt'] is bool
          ? j['quota_prompt'] as bool
          : quotaPrompt,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'quark_url': quarkUrl,
        'share_text': shareText,
        'share_tip': shareTip,
        'quota_title': quotaTitle,
        'quota_desc': quotaDesc,
        'quota_prompt': quotaPrompt,
      };
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  runApp(const JuZhouApp());
}

class JuZhouApp extends StatelessWidget {
  const JuZhouApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: kAppName,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: kShellBg,
        colorScheme: const ColorScheme.dark(
          surface: kShellBg,
          primary: kAccent,
        ),
        useMaterial3: true,
      ),
      home: const ShellPage(),
    );
  }
}

class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> {
  late final WebViewController _controller;

  int _domainIndex = 0;
  int _fallbackTries = 0;
  bool _loading = true;
  int _progress = 0;
  String? _fatalError;

  Widget? _fullscreenWidget;
  VoidCallback? _fullscreenHiddenCallback;

  DateTime? _lastBackAt;

  String _logoDataUri = '';
  String _toastMsg = '';
  Timer? _toastTimer;

  AppConfig _cfg = AppConfig.defaults;
  int _cfgVersion = 0;
  DateTime _lastCfgFetchAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime? _lastQuotaPromptAt;
  bool _shareSheetOpen = false;
  bool _controllerReady = false;
  /// 网页全屏（站点播放器全屏 / 壳层伪全屏）进行中：去掉安全区留白、隐藏系统栏、Android 转横屏
  bool _webFs = false;

  @override
  void initState() {
    super.initState();
    _loadConfigCache();
    unawaited(_refreshRemoteConfig());
    // Android：浏览状态锁竖屏，进网页播放器全屏时切横屏（见 onShowCustomWidget）。
    // iOS：不动方向（Info.plist 已放开竖/横），原生全屏与设备旋转交给系统处理。
    if (Platform.isAndroid) {
      SystemChrome.setPreferredOrientations(const [
        DeviceOrientation.portraitUp,
      ]);
    }
    _initController();
  }

  // ---------------- 远程配置（夸克分享链接等） ----------------

  Future<File?> _configCacheFile() async {
    try {
      final dir = await getApplicationSupportDirectory();
      return File('${dir.path}/jz_remote_config.json');
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadConfigCache() async {
    try {
      final f = await _configCacheFile();
      if (f == null || !await f.exists()) return;
      final j = jsonDecode(await f.readAsString());
      if (j is Map) {
        final m = j.cast<String, dynamic>();
        final body = m['config'];
        final ver = m['version'] is num ? (m['version'] as num).toInt() : 0;
        if (body is Map) {
          final next = _cfg.merge(body.cast<String, dynamic>());
          if (!mounted) return;
          setState(() {
            _cfg = next;
            _cfgVersion = ver;
          });
          _pushQuarkToPage();
        }
      }
    } catch (_) {}
  }

  Future<void> _saveConfigCache(AppConfig cfg, int version) async {
    try {
      final f = await _configCacheFile();
      if (f == null) return;
      await f.writeAsString(
          jsonEncode(<String, dynamic>{'version': version, 'config': cfg.toJson()}));
    } catch (_) {}
  }

  Future<String?> _httpGetText(String url, Duration timeout) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
      req.headers.set('Cache-Control', 'no-cache');
      final resp = await req.close().timeout(timeout);
      if (resp.statusCode != 200) {
        resp.drain<void>();
        return null;
      }
      final body = await resp.transform(utf8.decoder).join().timeout(timeout);
      return body;
    } catch (_) {
      return null;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _refreshRemoteConfig({
    Duration timeout = const Duration(seconds: 4),
  }) async {
    _lastCfgFetchAt = DateTime.now();
    // 多源并行拉取：CDN 有缓存延迟，谁的 version 最新用谁（老镜像自动被忽略）
    final results = await Future.wait(
      kRemoteConfigUrls.map((u) => _httpGetText(u, timeout)),
    );
    AppConfig? best;
    var bestVer = -1;
    for (final txt in results) {
      if (txt == null || txt.trim().isEmpty) continue;
      try {
        final j = jsonDecode(txt);
        if (j is! Map) continue;
        final m = j.cast<String, dynamic>();
        final ver = m['version'] is num ? (m['version'] as num).toInt() : 0;
        if (ver > bestVer) {
          bestVer = ver;
          best = _cfg.merge(m);
        }
      } catch (_) {
        continue;
      }
    }
    if (best == null) return;
    if (bestVer < _cfgVersion) return;
    final changed = jsonEncode(best.toJson()) != jsonEncode(_cfg.toJson());
    if (!changed) return;
    _cfgVersion = bestVer;
    if (mounted) setState(() => _cfg = best!);
    _pushQuarkToPage();
    unawaited(_saveConfigCache(best, bestVer));
  }

  /// 把最新夸克链接推给当前页面（分享弹窗里的链接实时跟随远程配置）
  void _pushQuarkToPage() {
    if (!_controllerReady) return;
    final q = jsonEncode(_cfg.quarkUrl);
    unawaited(
      _controller
          .runJavaScript('window.__jzSetQuark && window.__jzSetQuark($q);')
          .catchError((_) {}),
    );
  }

  @override
  void dispose() {
    _toastTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadLogo() async {
    try {
      final data = await rootBundle.load('assets/logo.png');
      _logoDataUri =
          'data:image/png;base64,${base64Encode(data.buffer.asUint8List())}';
    } catch (_) {
      _logoDataUri = '';
    }
  }

  Future<void> _initController() async {
    await _loadLogo();

    if (Platform.isIOS) {
      _controller = WebViewController.fromPlatformCreationParams(
        WebKitWebViewControllerCreationParams(
          allowsInlineMediaPlayback: true,
          mediaTypesRequiringUserAction: const <PlaybackMediaTypes>{},
        ),
      );
    } else {
      _controller = WebViewController();
    }
    _controllerReady = true;
    _controller
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..enableZoom(false)
      ..setBackgroundColor(kShellBg)
      ..addJavaScriptChannel(
        'JzShell',
        onMessageReceived: (JavaScriptMessage msg) {
          _onShellMessage(msg.message);
        },
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (_) {
            if (!mounted) return;
            setState(() {
              _loading = true;
              _fatalError = null;
            });
          },
          onProgress: (p) {
            if (!mounted) return;
            setState(() => _progress = p);
          },
          onPageFinished: (_) async {
            if (!mounted) return;
            setState(() {
              _loading = false;
              _fallbackTries = 0;
              _progress = 100;
            });
            await _injectShellScript();
          },
          onNavigationRequest: (NavigationRequest request) {
            final uri = Uri.tryParse(request.url);
            if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onWebResourceError: (WebResourceError error) {
            // 只处理主文档失败（图片/埋点/广告失败不算）
            if (error.isForMainFrame != true) return;
            _onMainFrameError(error);
          },
        ),
      );

    // Android 专属配置
    final platform = _controller.platform;
    if (platform is AndroidWebViewController) {
      final ua = await platform.getUserAgent();
      if (ua != null) {
        await platform.setUserAgent('$ua$kShellUserAgentSuffix');
      }
      await platform.setMediaPlaybackRequiresUserGesture(false);
      await platform.setBackgroundColor(kShellBg);
      await platform.setVerticalScrollBarEnabled(false);
      await platform.setHorizontalScrollBarEnabled(false);
      await platform.setCustomWidgetCallbacks(
        onShowCustomWidget: (Widget widget, VoidCallback onHide) {
          if (!mounted) return;
          setState(() {
            _fullscreenWidget = widget;
            _fullscreenHiddenCallback = onHide;
          });
          // 全屏自动横屏（左右哪个方向由重力感应决定）
          SystemChrome.setPreferredOrientations(const [
            DeviceOrientation.landscapeLeft,
            DeviceOrientation.landscapeRight,
          ]);
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
        },
        onHideCustomWidget: () {
          if (!mounted) return;
          setState(() => _fullscreenWidget = null);
          _fullscreenHiddenCallback = null;
          _restorePortrait();
        },
      );
    }

    await _loadDomain(0);
  }

  /// 注入壳层脚本：移动端适配 + 品牌/域名/广告/入口清理 + 分享拦截 + 全屏监听。
  Future<void> _injectShellScript() async {
    const raw = r"""
(function () {
  try {
    var LOGO = '__JZ_LOGO__';
    var QUARK = '__JZ_QUARK__';
    window.__jzQuark = QUARK;

    // 伪全屏：WebView 里原生 requestFullscreen 撑不满手机屏，改为接管 Fullscreen API，
    // 把目标播放器容器 fixed 铺满视口，并通知壳层隐藏系统栏/安全区/转横屏。
    if (!window.__jzPseudoFs) {
      window.__jzPseudoFs = true;
      var fsEl = null;
      var fsReportEl = null;
      var fsSavedCss = '';
      var fsExitBtn = null;
      var fireFsChange = function () {
        try { document.dispatchEvent(new Event('fullscreenchange')); } catch (e) {}
        try { document.dispatchEvent(new Event('webkitfullscreenchange')); } catch (e) {}
      };
      var removeFsExit = function () {
        try { if (fsExitBtn && fsExitBtn.parentNode) fsExitBtn.parentNode.removeChild(fsExitBtn); } catch (e) {}
        fsExitBtn = null;
      };
      var exitPseudoFs = function (notify) {
        try {
          if (fsEl) {
            fsEl.style.cssText = fsSavedCss;
            try { fsEl.classList.remove('jz-fs-el'); } catch (e) {}
          }
          fsEl = null;
          fsReportEl = null;
          document.documentElement.classList.remove('jz-fs');
          removeFsExit();
          if (notify !== false) {
            fireFsChange();
            try { window.JzShell && window.JzShell.postMessage(JSON.stringify({ fs: false })); } catch (e) {}
          }
        } catch (e) {}
      };
      window.__jzExitFs = function () { exitPseudoFs(true); };
      var enterPseudoFs = function (target) {
        try {
          var orig = target;
          if (!orig || orig.nodeType !== 1) orig = document.querySelector('.art-video-player, .movie-player-experience, video');
          var el = orig;
          if (!el) return;
          if (el.tagName === 'VIDEO') {
            el = el.closest('.art-video-player, .movie-player-experience, .global-player-host, .react-player-shell') || el;
          }
          if (fsEl === el) return;
          if (fsEl) exitPseudoFs(false);
          fsEl = el;
          fsReportEl = orig;
          fsSavedCss = el.style.cssText;
          try { el.classList.add('jz-fs-el'); } catch (e) {}
          el.style.setProperty('position', 'fixed', 'important');
          el.style.setProperty('inset', '0', 'important');
          el.style.setProperty('top', '0', 'important');
          el.style.setProperty('left', '0', 'important');
          el.style.setProperty('width', '100vw', 'important');
          el.style.setProperty('height', '100vh', 'important');
          el.style.setProperty('max-width', 'none', 'important');
          el.style.setProperty('max-height', 'none', 'important');
          el.style.setProperty('z-index', '2147483600', 'important');
          el.style.setProperty('background', '#000', 'important');
          el.style.setProperty('margin', '0', 'important');
          el.style.setProperty('border-radius', '0', 'important');
          document.documentElement.classList.add('jz-fs');
          removeFsExit();
          fireFsChange();
          try { window.JzShell && window.JzShell.postMessage(JSON.stringify({ fs: true })); } catch (e) {}
        } catch (e) {}
      };
      window.__jzEnterFs = enterPseudoFs;
      window.__jzPseudoActive = function () { return !!fsEl; };
      // 兜底：站点老代码把 fullscreenEnabled 缓存在模块加载时，按钮点了没反应 -> 自己兜
      if (!window.__jzFsFallback) {
        window.__jzFsFallback = true;
        document.addEventListener('click', function (ev) {
          try {
            var t = ev.target;
            if (!t || !t.closest) return;
            if (t.closest('#jz-fs-exit')) return;
            var btn = t.closest('.art-control-fullscreen, .art-control-fullscreenWeb, [aria-label="全屏"], [aria-label="进入全屏"], [title="全屏"], [title="进入全屏"]');
            if (!btn) return;
            var label = (btn.getAttribute('aria-label') || '') + ' ' + (btn.getAttribute('title') || '') + ' ' + (btn.textContent || '');
            if (label.indexOf('设置') >= 0) return;
            // 记录点击前状态：站点自己处理成功就不动，失败才由壳兜底（进/退都按“状态没变”判断）
            var wasActive = !!(window.__jzPseudoActive && window.__jzPseudoActive());
            setTimeout(function () {
              try {
                var nowActive = !!(window.__jzPseudoActive && window.__jzPseudoActive());
                if (wasActive) {
                  if (nowActive && window.__jzExitFs) window.__jzExitFs();
                  return;
                }
                if (nowActive) return;
                if (document.fullscreenElement) return;
                if (document.documentElement.classList.contains('jz-fs')) return;
                var host = document.querySelector('.art-video-player, .movie-player-experience');
                if (host && window.__jzEnterFs) window.__jzEnterFs(host);
              } catch (e) {}
            }, 200);
          } catch (e) {}
        }, true);
      }
      try {
        Object.defineProperty(document, 'fullscreenEnabled', { get: function () { return true; }, configurable: true });
        Object.defineProperty(document, 'webkitFullscreenEnabled', { get: function () { return true; }, configurable: true });
        Object.defineProperty(document, 'fullscreenElement', { get: function () { return fsReportEl || fsEl; }, configurable: true });
        Object.defineProperty(document, 'webkitFullscreenElement', { get: function () { return fsReportEl || fsEl; }, configurable: true });
      } catch (e) {}
      var jzReqFs = function () {
        if (fsEl) { exitPseudoFs(true); return Promise.resolve(); }
        enterPseudoFs(this);
        return Promise.resolve();
      };
      var jzExitFs = function () { exitPseudoFs(true); return Promise.resolve(); };
      try { Element.prototype.requestFullscreen = jzReqFs; } catch (e) {}
      try { Element.prototype.webkitRequestFullscreen = jzReqFs; } catch (e) {}
      try { Document.prototype.exitFullscreen = jzExitFs; } catch (e) {}
      try { Document.prototype.webkitExitFullscreen = jzExitFs; } catch (e) {}
      try {
        HTMLVideoElement.prototype.webkitEnterFullscreen = function () {
          if (fsEl) { exitPseudoFs(true); return; }
          enterPseudoFs(this.closest('.art-video-player, .movie-player-experience') || this);
        };
      } catch (e) {}
      try { HTMLVideoElement.prototype.webkitExitFullscreen = function () { exitPseudoFs(true); }; } catch (e) {}
    }
    var hostSet = {};
    ['zhaoju5.ai', 'zhaoju6.com', 'baipiaozhe.ai'].forEach(function (h) { hostSet[h] = 1; });

    var vp = document.querySelector('meta[name=viewport]');
    if (vp) {
      var c = vp.getAttribute('content') || '';
      if (c.indexOf('viewport-fit=cover') === -1) {
        vp.setAttribute('content', c ? c + ', viewport-fit=cover' : 'viewport-fit=cover');
      }
    }
    if (!document.getElementById('jz-shell-style')) {
      var st = document.createElement('style');
      st.id = 'jz-shell-style';
      st.textContent =
        'html,body{overscroll-behavior-y:none;-webkit-tap-highlight-color:transparent}' +
        '::-webkit-scrollbar{display:none;width:0;height:0;}' +
        // 域名小字
        '.product-brand-copy small{display:none!important}' +
        // 分享弹窗里的二维码（扫出来是站方原链接，去掉；分享码与复制/分享按钮保留）
        '.dpd-share-qr{display:none!important}' +
        // 伪全屏：铺满时锁滚动 + 视频铺满容器 + 隐藏站点顶栏/底部栏等壳外元素
        'html.jz-fs,html.jz-fs body{overflow:hidden!important;background:#000!important}' +
        'html.jz-fs .movie-player-page-header,html.jz-fs .movie-app-header,' +
        'html.jz-fs .product-page-header,html.jz-fs .app-page-header-row,' +
        'html.jz-fs .movie-bottom-nav,html.jz-fs .app-bottom-nav,' +
        'html.jz-fs .player-download-app-button{' +
        'display:none!important}' +
        '.jz-fs-el video{width:100%!important;height:100%!important;object-fit:contain!important}' +
        '.jz-fs-el .art-video-player,.jz-fs-el .art-video{width:100%!important;height:100%!important}' +
        // 广告位 / 开屏广告 / 站内公告
        '.movie-content-grid-ad,.movie-player-top-grid-ad,.movie-player-info-ad-slot,' +
        '.movie-player-info-ad-grid,.player-download-app-button,' +
        '.site-announcement-viewport,[aria-label="站内通知"],' +
        '[aria-label="推广广告"],[aria-label="播放器顶部广告"],[aria-label="开屏广告"],' +
        '[aria-label="上排广告"],[aria-label="下排广告"],' +
        '[aria-label="视频广告防骗提醒"]{display:none!important}';
      (document.head || document.documentElement).appendChild(st);
    }

    if (!window.__jzDom) {
      window.__jzDom = true;
      var hideEl = function (el) {
        if (el && el.style && el.style.display !== 'none') el.style.display = 'none';
      };
      var HIDE_TEXTS = {'扫一扫': 1, '通知': 1, 'APP': 1, '应用下载': 1, '更新': 1, '片单': 1};

      var postShell = function (obj) {
        try { window.JzShell && window.JzShell.postMessage(JSON.stringify(obj)); } catch (e) {}
      };
      var jzFieldValue = function (dlg, label) {
        try {
          var fields = dlg.querySelectorAll('.dpd-share-field');
          for (var i = 0; i < fields.length; i++) {
            var sm = fields[i].querySelector('small');
            if (sm && (sm.textContent || '').trim() === label) {
              var st = fields[i].querySelector('strong');
              return st ? (st.textContent || '').trim() : '';
            }
          }
        } catch (e) {}
        return '';
      };
      // 分享弹窗：外部分享链接显示为夸克网盘链接、二维码隐藏（分享码/入口/原邀请逻辑不动）
      var swapShareLink = function () {
        try {
          var q = window.__jzQuark || QUARK || '';
          if (!q) return;
          var boxes = document.querySelectorAll('.dpd-share-dialog,.dpd-share-embedded');
          for (var b = 0; b < boxes.length; b++) {
            var qrs = boxes[b].querySelectorAll('.dpd-share-qr');
            for (var r = 0; r < qrs.length; r++) hideEl(qrs[r]);
            var fields = boxes[b].querySelectorAll('.dpd-share-field');
            for (var f = 0; f < fields.length; f++) {
              var small = fields[f].querySelector('small');
              if (!small) continue;
              if ((small.textContent || '').indexOf('外部分享链接') < 0) continue;
              var strong = fields[f].querySelector('strong');
              if (strong && (strong.textContent || '').trim() !== q) strong.textContent = q;
            }
          }
        } catch (e) {}
      };
      window.__jzSwapShare = swapShareLink;
      window.__jzSetQuark = function (u) {
        try {
          if (typeof u === 'string' && u) window.__jzQuark = u;
          swapShareLink();
        } catch (e) {}
      };
      // 额度用完提醒里点「去分享给好友」-> 点站点自带的分享入口，打开原生分享弹窗
      window.__jzOpenShare = function () {
        try {
          var cands = document.querySelectorAll('a,button,[role="tab"],[role="button"]');
          for (var i = 0; i < cands.length; i++) {
            var el = cands[i];
            var rc = el.getBoundingClientRect ? el.getBoundingClientRect() : null;
            if (!rc || rc.width <= 0 || rc.height <= 0) continue;
            var tx = (el.textContent || '').trim();
            var al = el.getAttribute('aria-label') || '';
            if (tx === '分享' || al === '分享这个剧' || al === '分享') { el.click(); return; }
          }
        } catch (e) {}
        postShell({ action: 'noShareEntry' });
      };

      var applyDom = function () {
        try {
          // 标题里的站名替换
          if (document.title && document.title.indexOf('找剧AI') >= 0) {
            document.title = document.title.split('找剧AI').join('找剧');
          }
          // 站点 logo -> 兔子 logo
          var imgs = document.querySelectorAll('img');
          for (var i = 0; i < imgs.length; i++) {
            var im = imgs[i];
            if (im.src && im.src.indexOf('zhaoju-z-play') >= 0 && im.src.indexOf('data:image') !== 0) {
              im.src = LOGO;
            }
          }
          // 域名小字（small/span 叶子）
          var sm = document.querySelectorAll('small,span');
          for (var k = 0; k < sm.length; k++) {
            if (sm[k].children.length > 0) continue;
            var stx = (sm[k].textContent || '').trim().toLowerCase();
            if (stx && hostSet[stx]) hideEl(sm[k]);
          }
          // 去掉的入口（分享弹窗里的入口保持原样：发现片单 / 输入分享码）
          var els = document.querySelectorAll('a,button,[role="tab"],[role="button"]');
          for (var j = 0; j < els.length; j++) {
            var el = els[j];
            if (el.closest && el.closest('.dpd-share-dialog,.dpd-share-embedded,.dpd-share-playlists')) continue;
            var tx = (el.textContent || '').trim();
            var al = el.getAttribute ? (el.getAttribute('aria-label') || '') : '';
            if (HIDE_TEXTS[tx] || HIDE_TEXTS[al]) { hideEl(el); continue; }
            if (tx.indexOf('片单') >= 0 || al.indexOf('片单') >= 0) { hideEl(el); continue; }
            if (tx.indexOf('下载 APP') >= 0 || tx.indexOf('下载APP') >= 0 || tx.indexOf('去下载APP') >= 0) { hideEl(el); continue; }
          }
          swapShareLink();
          // 片单列表页仍回首页；但保留 /playlists/explore（发现片单 / 输入分享码）
          if (location.pathname.indexOf('/playlists') === 0 && location.pathname.indexOf('/playlists/explore') !== 0) { location.replace('/'); }
        } catch (e) {}
      };

      // 轻量品牌替换：每轮都跑（只查叶子元素，成本低，能盖住站点晚渲染的页头）
      var fixBrand = function () {
        try {
          if (document.title && document.title.indexOf('找剧AI') >= 0) {
            document.title = document.title.split('找剧AI').join('找剧');
          }
          var cand = document.querySelectorAll('strong,b,h1,h2,h3,span,div,a,button,p');
          for (var i = 0; i < cand.length; i++) {
            var c = cand[i];
            if (c.children.length === 0 && (c.textContent || '').indexOf('找剧AI') >= 0) {
              c.textContent = (c.textContent || '').split('找剧AI').join('找剧');
            }
          }
          // 拆开渲染的“找剧 + AI”（如页头把 AI 单独放进一个 span 上色）：藏掉 AI 那一片
          var leaves = document.querySelectorAll('span,strong,b,em,i');
          for (var k = 0; k < leaves.length; k++) {
            var lf = leaves[k];
            if (lf.children.length !== 0) continue;
            if ((lf.textContent || '').trim() !== 'AI') continue;
            var pe = lf.parentElement;
            if (pe && (pe.textContent || '').trim() === '找剧AI') {
              hideEl(lf);
            }
          }
          var attrs = document.querySelectorAll('[aria-label*="找剧AI"],[title*="找剧AI"]');
          for (var j = 0; j < attrs.length; j++) {
            var al = attrs[j].getAttribute('aria-label');
            var ti = attrs[j].getAttribute('title');
            if (al && al.indexOf('找剧AI') >= 0) attrs[j].setAttribute('aria-label', al.split('找剧AI').join('找剧'));
            if (ti && ti.indexOf('找剧AI') >= 0) attrs[j].setAttribute('title', ti.split('找剧AI').join('找剧'));
          }
        } catch (e) {}
      };

      var replaceBrandText = function () {
        try {
          if (!document.body) return;
          var w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          var n = 0;
          while (w.nextNode() && n < 3000) {
            n++;
            var node = w.currentNode;
            if (node.nodeValue && node.nodeValue.indexOf('找剧AI') >= 0) {
              node.nodeValue = node.nodeValue.split('找剧AI').join('找剧');
            }
          }
        } catch (e) {}
      };

      var timer = null;
      var run = function () {
        applyDom();
        fixBrand();
        var now = Date.now();
        if (location.href !== window.__jzLastHref) {
          window.__jzLastHref = location.href;
          window.__jzBrandUntil = now + 3000;
        }
        // 路由切换后的 3 秒内做全文扫描（站点异步渲染的标题/页头晚于首帧）
        if (now < (window.__jzBrandUntil || 0)) {
          replaceBrandText();
          applyDom();
        }
      };
      var schedule = function () {
        if (timer) return;
        timer = setTimeout(function () { timer = null; run(); }, 150);
      };
      try {
        new MutationObserver(schedule).observe(document.body || document.documentElement, { childList: true, subtree: true });
      } catch (e) {}
      run();

      // 分享弹窗拦截：弹窗里的“外部分享链接”已显示成夸克网盘链接；复制/系统分享走夸克链接（我的分享码原样保留）
      document.addEventListener('click', function (ev) {
        try {
          var t = ev.target;
          if (!t || !t.closest) return;
          var dlg = t.closest('.dpd-share-dialog,.dpd-share-embedded');
          if (!dlg) return;
          var q = window.__jzQuark || QUARK || '';
          if (!q) return;
          // 1) “外部分享链接”那一行的复制按钮
          var field = t.closest('.dpd-share-field');
          var btn = t.closest('button');
          if (field && btn) {
            var sm = field.querySelector('small');
            if (sm && (sm.textContent || '').indexOf('外部分享链接') >= 0) {
              ev.preventDefault(); ev.stopPropagation(); ev.stopImmediatePropagation();
              postShell({ action: 'copy', text: q, toast: '外部分享链接已复制' });
              return;
            }
          }
          // 2) “复制链接” / “复制链接和密码”
          if (t.closest('.dpd-share-copy-action')) {
            var code = jzFieldValue(dlg, '我的分享码');
            var pwd = jzFieldValue(dlg, '片单访问密码');
            var parts = [];
            if (code) parts.push('分享码：' + code);
            if (pwd) parts.push('访问密码：' + pwd);
            parts.push(q);
            ev.preventDefault(); ev.stopPropagation(); ev.stopImmediatePropagation();
            postShell({ action: 'copy', text: parts.join(' '), toast: pwd ? '链接和密码已复制' : '外部分享链接已复制' });
            return;
          }
          // 3) “分享”按钮 -> 系统分享（夸克链接 + 我的分享码）
          if (t.closest('.dpd-share-action')) {
            ev.preventDefault(); ev.stopPropagation(); ev.stopImmediatePropagation();
            postShell({ action: 'shareInvite', code: jzFieldValue(dlg, '我的分享码') });
            return;
          }
        } catch (e) {}
      }, true);
    }

    // 全屏状态变化通知壳：真全屏(fullscreenchange) + 站点网页全屏(artplayer 把 art-fullscreen-web 加在播放器 div 上，iOS 常见)
    if (!window.__jzFsWatch) {
      window.__jzFsWatch = true;
      var postFs = function (on) {
        try { window.JzShell && window.JzShell.postMessage(JSON.stringify({ fs: !!on })); } catch (e) {}
      };
      var lastFsState = null;
      var siteFsOn = function () {
        if (document.fullscreenElement || document.webkitFullscreenElement) return true;
        try {
          if (document.querySelector('.art-fullscreen-web, .art-fullscreen')) return true;
          if (document.documentElement && document.documentElement.classList &&
              document.documentElement.classList.contains('art-fullscreen-web')) return true;
        } catch (e) {}
        return false;
      };
      var checkFs = function () {
        try {
          var pseudo = !!(window.__jzPseudoActive && window.__jzPseudoActive());
          var on = siteFsOn();
          // 站点自己的网页全屏：同步 html.jz-fs（隐藏站点顶栏/锁滚动/视频铺满）
          if (!pseudo) {
            if (on) {
              if (!document.documentElement.classList.contains('jz-fs')) document.documentElement.classList.add('jz-fs');
            } else {
              if (document.documentElement.classList.contains('jz-fs')) document.documentElement.classList.remove('jz-fs');
            }
          }
          var state = on || pseudo;
          if (state !== lastFsState) {
            lastFsState = state;
            postFs(state);
          }
        } catch (e) {}
      };
      document.addEventListener('fullscreenchange', checkFs);
      document.addEventListener('webkitfullscreenchange', checkFs);
      try {
        new MutationObserver(checkFs).observe(document.body || document.documentElement, {
          attributes: true, attributeFilter: ['class'], subtree: true, childList: true
        });
      } catch (e) {}
      setInterval(checkFs, 350);
      checkFs();
    }

    // 额度不足监测：站方弹「词元不足」弹窗/提示 -> 隐藏它，并通知壳弹出“分享得额度”面板
    if (!window.__jzQuotaWatch) {
      window.__jzQuotaWatch = true;
      var lastQuotaAt = 0;
      var hideQuotaNode = function (el) {
        try {
          if (!el || !el.style) return;
          el.style.display = 'none';
          // 往上找遮罩/弹层容器一起藏掉（只认类名像遮罩的，避免误伤页面主体）
          var p = el.parentElement;
          for (var k = 0; k < 4 && p && p !== document.body; k++) {
            var cls = typeof p.className === 'string' ? p.className : '';
            if (/overlay|backdrop|mask|modal|dialog|portal|layer/i.test(cls)) {
              p.style.display = 'none';
            }
            p = p.parentElement;
          }
        } catch (e) {}
      };
      var quotaHit = function () {
        try {
          var now = Date.now();
          if (now - lastQuotaAt < 3000) return;
          var body = document.body;
          if (!body) return;
          if ((body.textContent || '').indexOf('词元不足') < 0) return;
          var nodes = document.querySelectorAll('[role="dialog"],.midnight-collection-dialog,[class*="dialog"],[class*="modal"],[class*="toast"],[class*="popover"],[class*="banner"]');
          for (var i = 0; i < nodes.length; i++) {
            var t = nodes[i].textContent || '';
            if (t.indexOf('词元不足') >= 0 && t.length < 900) hideQuotaNode(nodes[i]);
          }
          lastQuotaAt = now;
          try { window.JzShell && window.JzShell.postMessage(JSON.stringify({ action: 'quota' })); } catch (e2) {}
        } catch (e) {}
      };
      window.__jzQuotaHit = quotaHit;
      setInterval(quotaHit, 800);
      // __JZ_TEST_QUOTA_HOOK__
    }
  } catch (e) {}
})();
""";
    try {
      // b7 真机自测用：页面加载 4 秒后伪造一条站方“词元不足”弹窗，验证“提示→弹分享面板”链路；
      // 正式包把该常量置 false（见 kInjectQuotaTestHook）。
      final testHook = kInjectQuotaTestHook
          ? "setTimeout(function(){try{var d=document.createElement('div');d.setAttribute('role','dialog');d.textContent='当前词元不足，无法播放。';document.body.appendChild(d);}catch(e){}},4000);"
          : '';
      final quarkLiteral = _cfg.quarkUrl.replaceAll("'", '');
      await _controller.runJavaScript(
        raw
            .replaceAll('__JZ_LOGO__', _logoDataUri)
            .replaceAll('__JZ_QUARK__', quarkLiteral)
            .replaceAll('// __JZ_TEST_QUOTA_HOOK__', testHook),
      );
    } catch (_) {
      // 注入失败不影响打开网页
    }
  }

  /// 网页消息回调：分享弹窗复制/分享 / 额度不足 / 全屏状态
  void _onShellMessage(String message) {
    if (!mounted) return;
    try {
      final data = jsonDecode(message);
      if (data is! Map) return;
      if (data['action'] == 'copy') {
        final text = data['text'];
        final toast = data['toast'];
        if (text is String && text.isNotEmpty) {
          unawaited(_copyFromPage(
              text, toast is String ? toast : ''));
        }
        return;
      }
      if (data['action'] == 'shareInvite') {
        final code = data['code'];
        unawaited(_shareInviteLink(code is String ? code.trim() : ''));
        return;
      }
      if (data['action'] == 'noShareEntry') {
        _showToast('没找到分享入口，请点击页面上的分享按钮');
        return;
      }
      if (data['action'] == 'quota') {
        _onQuotaInsufficient();
        return;
      }
      if (data['fs'] is bool) {
        _applyFullscreenChrome(data['fs'] as bool);
      }
    } catch (_) {
      // 非法消息忽略
    }
  }

  // ---------------- 分享（站方原生分享码 + 外链换成夸克网盘） ----------------

  Future<void> _copyFromPage(String text, String toast) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    _showToast(toast.isEmpty ? '已复制' : toast);
  }

  /// 系统分享：夸克网盘链接 + 用户自己的分享码（格式对齐站方原文案）
  Future<void> _shareInviteLink(String code) async {
    final q = _cfg.quarkUrl;
    final text = code.isNotEmpty
        ? '我的找剧分享码：$code\n$q'
        : '一起用找剧发现好片。\n$q';
    try {
      await SharePlus.instance.share(ShareParams(text: text));
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) _showToast('分享内容已复制');
    }
  }

  /// 让页面点它自己的分享入口（会打开站方原生分享弹窗，链接由注入脚本换成夸克）
  Future<void> _openSiteShare() async {
    try {
      await _controller
          .runJavaScript('window.__jzOpenShare && window.__jzOpenShare();');
    } catch (_) {}
  }

  /// 页面出现「词元不足」：弹提醒面板（带冷却，避免连续骚扰）
  void _onQuotaInsufficient() {
    if (!mounted) return;
    if (!_cfg.quotaPrompt) return;
    final now = DateTime.now();
    if (_lastQuotaPromptAt != null &&
        now.difference(_lastQuotaPromptAt!) < const Duration(minutes: 5)) {
      return;
    }
    _lastQuotaPromptAt = now;
    unawaited(_showQuotaSheet());
  }

  Future<void> _showQuotaSheet() async {
    if (_shareSheetOpen) return;
    _shareSheetOpen = true;
    // 打开前顺手刷新一次远程配置（超过 30 秒没拉过才拉；超时 1.2 秒走缓存，不卡面板）
    if (DateTime.now().difference(_lastCfgFetchAt) >
        const Duration(seconds: 30)) {
      await _refreshRemoteConfig(timeout: const Duration(milliseconds: 1200));
    }
    if (!mounted) {
      _shareSheetOpen = false;
      return;
    }
    try {
      await showModalBottomSheet<void>(
        context: context,
        backgroundColor: Colors.transparent,
        barrierColor: const Color(0x9E000000),
        isScrollControlled: true,
        builder: (ctx) {
          return _QuotaSheet(
            cfg: _cfg,
            onShare: () async {
              Navigator.of(ctx).pop();
              await _openSiteShare();
            },
          );
        },
      );
    } finally {
      _shareSheetOpen = false;
    }
  }

  void _showToast(String msg) {
    _toastTimer?.cancel();
    setState(() => _toastMsg = msg);
    _toastTimer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted) setState(() => _toastMsg = '');
    });
  }

  Future<void> _loadDomain(int index) async {
    final i = index.clamp(0, kShellDomains.length - 1);
    if (!mounted) return;
    setState(() {
      _domainIndex = i;
      _fatalError = null;
      _loading = true;
      _progress = 0;
    });
    await _controller.loadRequest(Uri.parse('${kShellDomains[i]}/'));
  }

  void _onMainFrameError(WebResourceError error) {
    if (!mounted) return;
    _fallbackTries += 1;
    if (_fallbackTries < kShellDomains.length) {
      final next = (_domainIndex + 1) % kShellDomains.length;
      setState(() {
        _fatalError = null;
        _loading = true;
      });
      // 给一点缓冲再换线，防瞬断连跳
      Future<void>.delayed(const Duration(milliseconds: 350), () {
        if (mounted) _loadDomain(next);
      });
    } else {
      setState(() {
        _loading = false;
        _fatalError = '暂时连不上（${error.description}）';
      });
    }
  }

  Future<void> _retry() async {
    _fallbackTries = 0;
    await _loadDomain(_domainIndex);
  }

  /// 退出全屏后回到竖屏浏览（仅 Android；iOS 交给系统方向）
  void _restorePortrait() {
    if (!Platform.isAndroid) return;
    SystemChrome.setPreferredOrientations(const [
      DeviceOrientation.portraitUp,
    ]);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
  }

  /// 网页全屏（站点播放器全屏 / 伪全屏）时：Android 转横屏 + 隐藏状态栏/导航栏；退出时恢复
  void _applyFullscreenChrome(bool on) {
    if (mounted && _webFs != on) setState(() => _webFs = on);
    if (Platform.isAndroid) {
      if (on) {
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      } else {
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
        ]);
        SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      }
    } else {
      // iOS：全屏也锁横屏（设备旋转锁开着也能横过来），并隐藏状态栏；退出回竖屏
      if (on) {
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ]);
        try {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: []);
        } catch (_) {}
      } else {
        SystemChrome.setPreferredOrientations(const [
          DeviceOrientation.portraitUp,
        ]);
        try {
          SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
        } catch (_) {}
      }
    }
  }

  Future<void> _exitWebFullscreen() async {
    _applyFullscreenChrome(false);
    try {
      await _controller
          .runJavaScript('window.__jzExitFs && window.__jzExitFs();');
    } catch (_) {}
  }

  void _exitFullscreen() {
    final cb = _fullscreenHiddenCallback;
    setState(() {
      _fullscreenWidget = null;
      _fullscreenHiddenCallback = null;
    });
    _restorePortrait();
    cb?.call();
  }

  Future<void> _handleBack() async {
    if (_fullscreenWidget != null) {
      _exitFullscreen();
      return;
    }
    if (_webFs) {
      await _exitWebFullscreen();
      return;
    }
    if (await _controller.canGoBack()) {
      await _controller.goBack();
      return;
    }
    final now = DateTime.now();
    if (_lastBackAt == null ||
        now.difference(_lastBackAt!) > const Duration(seconds: 2)) {
      _lastBackAt = now;
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(
              content: Text('再按一次返回退出'),
              duration: Duration(seconds: 2),
              behavior: SnackBarBehavior.floating,
            ),
          );
      }
      return;
    }
    await SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.of(context).padding.top;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBack();
      },
      child: Scaffold(
        backgroundColor: kShellBg,
        body: Stack(
          children: [
            Positioned.fill(
              child: SafeArea(
                top: !_webFs,
                bottom: !_webFs,
                left: !_webFs,
                right: !_webFs,
                child: WebViewWidget(controller: _controller),
              ),
            ),

            // 顶部细进度条（网页加载时）
            if (_loading && _fatalError == null)
              Positioned(
                top: topInset,
                left: 0,
                right: 0,
                child: SizedBox(
                  height: 2,
                  child: LinearProgressIndicator(
                    value: _progress > 0 && _progress < 100
                        ? _progress / 100
                        : null,
                    minHeight: 2,
                    backgroundColor: Colors.transparent,
                    valueColor: const AlwaysStoppedAnimation<Color>(kAccent),
                  ),
                ),
              ),

            // 全部域名都打不开时的兜底页
            if (_fatalError != null)
              Positioned.fill(
                child: ColoredBox(
                  color: kShellBg,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 32),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.wifi_off_rounded,
                              size: 56, color: Color(0xFF6B6F76)),
                          const SizedBox(height: 16),
                          const Text(
                            '网络好像不通',
                            style: TextStyle(
                                fontSize: 18, fontWeight: FontWeight.w700),
                          ),
                          const SizedBox(height: 8),
                          Text(
                            _fatalError!,
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                                fontSize: 12, color: Color(0xFF9AA0A6)),
                          ),
                          const SizedBox(height: 20),
                          FilledButton(
                            onPressed: _retry,
                            child: const Text('重试'),
                          ),
                          const SizedBox(height: 10),
                          TextButton(
                            onPressed: () {
                              _fallbackTries = 0;
                              _loadDomain(
                                  (_domainIndex + 1) % kShellDomains.length);
                            },
                            child: Text(
                                '换一条线路（当前 ${Uri.parse(kShellDomains[_domainIndex]).host}）'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

            // 复制/分享结果提示
            if (_toastMsg.isNotEmpty)
              Positioned(
                left: 20,
                right: 20,
                bottom: 96,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xFF20362C),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0x7334D399)),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.check_circle,
                            size: 16, color: Color(0xFF34D399)),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            _toastMsg,
                            style: const TextStyle(
                              color: Color(0xFFB9F6DC),
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),

            // 网页视频全屏（原生自定义视图覆盖）
            if (_fullscreenWidget != null)
              Positioned.fill(
                child: ColoredBox(
                  color: Colors.black,
                  child: _fullscreenWidget!,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// 额度用完提醒面板：点「去分享给好友」走站点原生分享弹窗（我的分享码 + 夸克网盘外链）
class _QuotaSheet extends StatelessWidget {
  const _QuotaSheet({required this.cfg, required this.onShare});

  final AppConfig cfg;
  final Future<void> Function() onShare;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: Container(
        decoration: const BoxDecoration(
          color: kSheetBg,
          borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
          border: Border(top: BorderSide(color: Color(0x1AFFFFFF))),
        ),
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 28),
        child: SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 38,
                height: 4,
                decoration: BoxDecoration(
                  color: const Color(0x38FFFFFF),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              const SizedBox(height: 14),
              // 额度用完提醒卡
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(13, 11, 13, 12),
                decoration: BoxDecoration(
                  color: const Color(0x1FC8A24A),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: const Color(0x66F5C451)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Padding(
                      padding: EdgeInsets.only(top: 1),
                      child: Icon(Icons.bolt_rounded,
                          size: 20, color: Color(0xFFF5C451)),
                    ),
                    const SizedBox(width: 9),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            cfg.quotaTitle,
                            style: const TextStyle(
                              fontSize: 14.5,
                              fontWeight: FontWeight.w900,
                              color: Color(0xFFFFD97A),
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            cfg.quotaDesc,
                            style: const TextStyle(
                              fontSize: 12.5,
                              height: 1.5,
                              color: Color(0xD9FFE9B8),
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),
              const Text('分享给好友 得额度',
                  style: TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
              const SizedBox(height: 6),
              Text(
                cfg.shareTip,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    fontSize: 12.5, height: 1.5, color: Color(0x94FFFFFF)),
              ),
              const SizedBox(height: 16),
              GestureDetector(
                onTap: onShare,
                child: Container(
                  height: 50,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    gradient: const LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Color(0xFF2CC0FF), Color(0xFF0092DE)],
                    ),
                    boxShadow: const [
                      BoxShadow(
                        color: Color(0x5200A0F0),
                        blurRadius: 24,
                        offset: Offset(0, 10),
                      ),
                    ],
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.ios_share_rounded,
                          size: 18, color: Color(0xFF001A26)),
                      SizedBox(width: 8),
                      Text('去分享给好友',
                          style: TextStyle(
                              fontSize: 15.5,
                              fontWeight: FontWeight.w900,
                              color: Color(0xFF001A26))),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 14),
              const Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  _FinePill('分享带我的分享码'),
                  SizedBox(width: 7),
                  Text('好友填码注册即可提额',
                      style: TextStyle(
                          fontSize: 11, color: Color(0x73FFFFFF))),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FinePill extends StatelessWidget {
  const _FinePill(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: const Color(0x17FFFFFF)),
      ),
      child: Text(text,
          style: const TextStyle(fontSize: 11, color: Color(0x73FFFFFF))),
    );
  }
}
