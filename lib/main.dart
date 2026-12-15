import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io' show HttpClient, ContentType;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:audioplayers/audioplayers.dart';

// 用户指定的新默认链接（Cloudflare 隧道）
const String TARGET_URL = 'https://herb-postposted-salem-drain.trycloudflare.com';
const Map<String, String> NGROK_HEADERS = {
  'ngrok-skip-browser-warning': 'true',
  'User-Agent':
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
};

// 给页面内所有 fetch / XHR 子请求统一补上放行头（Cloudflare 隧道无害，保留兼容）
const String FETCH_PATCH = """
(function() {
  if (window.__ngrokPatched) return;
  window.__ngrokPatched = true;
  var origFetch = window.fetch;
  window.fetch = function(input, init) {
    init = init || {};
    init.headers = init.headers || {};
    try {
      if (init.headers instanceof Headers) {
        init.headers.set('ngrok-skip-browser-warning', 'true');
      } else if (Array.isArray(init.headers)) {
        init.headers.push(['ngrok-skip-browser-warning', 'true']);
      } else {
        init.headers['ngrok-skip-browser-warning'] = 'true';
      }
    } catch (e) {}
    return origFetch.call(this, input, init);
  };
  var origOpen = XMLHttpRequest.prototype.open;
  var origSend = XMLHttpRequest.prototype.send;
  XMLHttpRequest.prototype.open = function() {
    this.__ngrokHeaderAdded = false;
    return origOpen.apply(this, arguments);
  };
  XMLHttpRequest.prototype.send = function() {
    try {
      if (!this.__ngrokHeaderAdded) {
        this.setRequestHeader('ngrok-skip-browser-warning', 'true');
        this.__ngrokHeaderAdded = true;
      }
    } catch (e) {}
    return origSend.apply(this, arguments);
  };
})();
""";

// 前端提醒注入：轮询服务端通知事件，弹 App 内顶部横幅 + 回调 Flutter 弹系统通知
const String NOTIFY_PATCH = """
(function() {
  if (window.__yzNotifyPatched) return;
  window.__yzNotifyPatched = true;
  var KEY = 'yz_notify_ios_since';
  var since = 0;
  try { since = parseInt(localStorage.getItem(KEY) || '0', 10) || 0; } catch (e) {}

  function banner(title, body) {
    try {
      var box = document.getElementById('__yz_ios_banner');
      if (!box) {
        box = document.createElement('div');
        box.id = '__yz_ios_banner';
        box.style.cssText = 'position:fixed;top:6px;left:8px;right:8px;z-index:2147483647;' +
          'background:#1e2436;color:#fff;border:1px solid #3b4565;border-radius:14px;' +
          'padding:12px 16px;font:14px system-ui;box-shadow:0 8px 24px rgba(0,0,0,.45);';
        box.onclick = function() { box.style.display = 'none'; };
        (document.body || document.documentElement).appendChild(box);
      }
      box.innerHTML = '<b style="font-size:15px">' + title + '</b><br>' +
        '<span style="color:#c7d2fe">' + body + '</span>';
      box.style.display = 'block';
      clearTimeout(window.__yzBannerTimer);
      window.__yzBannerTimer = setTimeout(function() { box.style.display = 'none'; }, 7000);
    } catch (e) {}
  }

  setInterval(async function() {
    var me = '';
    try { me = localStorage.getItem('yz_id') || ''; } catch (e) {}
    if (!me) return;
    try {
      var r = await fetch('/api/notify/poll?me=' + encodeURIComponent(me) + '&since=' + since,
        { cache: 'no-store' });
      var d = await r.json();
      (d.events || []).forEach(function(e) {
        var seq = parseInt(e.seq || '0', 10);
        if (seq <= since) return;
        since = seq;
        try { localStorage.setItem(KEY, String(since)); } catch (_) {}
        var name = e.from_name || e.from || '好友';
        var isCall = e.type === 'call';
        var title = isCall ? ('来电 · ' + name) : (name + ' 发来消息');
        var body = isCall
          ? ((e.video ? '视频' : '语音') + '来电，点击进入 YzChat')
          : String(e.text || '').slice(0, 120);
        banner(title, body);
        try {
          window.callHandler('YzNotify', {
            t: title, b: body, call: isCall
          });
        } catch (_) {}
      });
    } catch (e) {}
  }, 3000);
})();
""";

const int MAX_RELOAD = 12;

final FlutterLocalNotificationsPlugin _notifications = FlutterLocalNotificationsPlugin();
final AudioPlayer _keepAlivePlayer = AudioPlayer();

// ===== APNs 远程推送：从原生拿到 device token 并注册到服务端 =====
const MethodChannel _apnsChannel = MethodChannel('com.yzchat/apns');
String? _apnsToken;

Future<void> _initApns() async {
  try {
    _apnsChannel.setMethodCallHandler((call) async {
      if (call.method == 'onToken') {
        final t = (call.arguments as String? ?? '').trim();
        if (t.isNotEmpty) {
          _apnsToken = t;
          await _registerApnsToken(t);
        }
      }
    });
    final t = (await _apnsChannel.invokeMethod<String>('getToken') ?? '').trim();
    if (t.isNotEmpty) {
      _apnsToken = t;
      await _registerApnsToken(t);
    }
  } catch (_) {}
}

/// 把 device token 上报服务端：me 存在 WebView localStorage 的 yz_id。
/// 登录完成前拿不到 me，这里做带重试的轮询，最多尝试 30 次（约 90 秒）。
Future<void> _registerApnsToken(String token) async {
  for (int i = 0; i < 30; i++) {
    String me = '';
    try {
      final v = await _controllerForApns?.evaluateJavascript(
        source: "(function(){try{return localStorage.getItem('yz_id')||'';}catch(e){return '';}})()",
      );
      me = (v ?? '').toString().trim();
    } catch (_) {}
    if (me.isNotEmpty) {
      try {
        final client = HttpClient();
        final req = await client.postUrl(Uri.parse('$TARGET_URL/api/apns/register'));
        req.headers.set('Content-Type', 'application/json');
        req.add(utf8.encode(jsonEncode({'me': me, 'token': token})));
        final resp = await req.close();
        await resp.drain<void>();
        client.close();
        return; // 注册成功
      } catch (_) {
        // 网络失败，稍后重试
      }
    }
    await Future.delayed(const Duration(seconds: 3));
  }
}

/// 当前 WebView 控制器引用（供 APNs 注册读取 yz_id）
InAppWebViewController? _controllerForApns;

/// iOS 静音音频保活：播放一段无声循环音频，让系统在后台不冻结 WebView 的轮询定时器。
/// 这是 iOS 上不依赖 APNs 推送时，最接近安卓前台服务常驻的做法。
Future<void> _startKeepAliveAudio() async {
  try {
    await _keepAlivePlayer.setVolume(0.0);
    await _keepAlivePlayer.setReleaseMode(ReleaseMode.loop);
    await _keepAlivePlayer.play(AssetSource('silence.wav'));
  } catch (e) {
    // 音频资源缺失不应影响主功能
  }
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _startKeepAliveAudio();

  // iOS 本地通知初始化并申请权限（锁屏/后台横幅的关键）
  const iosInit = DarwinInitializationSettings(
    requestAlertPermission: true,
    requestBadgePermission: true,
    requestSoundPermission: true,
  );
  await _notifications.initialize(InitializationSettings(iOS: iosInit));
  try {
    await _notifications
        .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
        ?.requestPermissions(alert: true, badge: true, sound: true);
  } catch (e) {}

  await Permission.microphone.request();
  await Permission.camera.request();
  _initApns();
  runApp(const MyApp());
}

Future<void> showSystemNotification(String title, String body, bool isCall) async {
  try {
    const iosDetails = DarwinNotificationDetails(
      presentAlert: true,
      presentBadge: true,
      presentSound: true,
    );
    await _notifications.show(
      DateTime.now().millisecondsSinceEpoch ~/ 1000 % 100000,
      title,
      body,
      const NotificationDetails(iOS: iosDetails),
      payload: isCall ? 'call' : 'message',
    );
  } catch (e) {}
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return const MaterialApp(
      debugShowCheckedModeBanner: false,
      home: BrowserScreen(),
    );
  }
}

class BrowserScreen extends StatefulWidget {
  const BrowserScreen({super.key});

  @override
  State<BrowserScreen> createState() => _BrowserScreenState();
}

class _BrowserScreenState extends State<BrowserScreen> {
  bool _loading = true;
  InAppWebViewController? _controller;
  Timer? _probeTimer;

  bool _friendListReady = false;
  int _reloadCount = 0;

  @override
  void initState() {
    super.initState();
    _probeTimer = Timer.periodic(const Duration(seconds: 3), (_) => _probe());
  }

  @override
  void dispose() {
    _probeTimer?.cancel();
    super.dispose();
  }

  Future<void> _probe() async {
    if (_controller == null || !mounted) return;
    if (_friendListReady) return;

    String status = 'WAIT_LOGIN';
    try {
      final res = await _controller!.evaluateJavascript(
        source: """
        (function() {
          try {
            var lv = document.getElementById('loginView');
            var logged = lv && getComputedStyle(lv).display === 'none';
            if (!logged) return 'WAIT_LOGIN';
            var cards = document.querySelectorAll('#friendsGrid .device-card').length;
            return cards > 0 ? 'READY' : 'NOT_READY';
          } catch (e) {
            return 'WAIT_LOGIN';
          }
        })();
        """,
      );
      final s = (res ?? '').toString();
      if (s.contains('READY') && !s.contains('NOT_READY')) {
        status = 'READY';
      } else if (s.contains('NOT_READY')) {
        status = 'NOT_READY';
      } else if (s.contains('WAIT_LOGIN')) {
        status = 'WAIT_LOGIN';
      }
    } catch (e) {
      return;
    }

    if (status == 'READY') {
      _friendListReady = true;
      _probeTimer?.cancel();
      // 已登录：此时 localStorage 里一定有 yz_id，立刻把 APNs token 注册到服务端
      if (_apnsToken != null && _apnsToken!.isNotEmpty) {
        _registerApnsToken(_apnsToken!);
      }
      return;
    }

    if (status == 'NOT_READY') {
      if (_reloadCount < MAX_RELOAD) {
        _reloadCount++;
        _reloadWithHeaders();
      } else {
        _probeTimer?.cancel();
      }
    }
  }

  void _reloadWithHeaders() {
    _controller?.loadUrl(
      urlRequest: URLRequest(url: Uri.parse(TARGET_URL), headers: NGROK_HEADERS),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            InAppWebView(
              initialUrlRequest: URLRequest(
                url: Uri.parse(TARGET_URL),
                headers: NGROK_HEADERS,
              ),
              initialUserScripts: UnmodifiableListView<UserScript>([
                UserScript(
                  groupName: 'ngrok',
                  injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                  source: FETCH_PATCH,
                ),
                UserScript(
                  groupName: 'yznotify',
                  injectionTime: UserScriptInjectionTime.AT_DOCUMENT_END,
                  source: NOTIFY_PATCH,
                ),
              ]),
              initialOptions: InAppWebViewGroupOptions(
                crossPlatform: InAppWebViewOptions(
                  javaScriptEnabled: true,
                  mediaPlaybackRequiresUserGesture: false,
                ),
                ios: IOSInAppWebViewOptions(
                  allowsInlineMediaPlayback: true,
                ),
              ),
              onWebViewCreated: (controller) {
                _controller = controller;
                _controllerForApns = controller;
                controller.addJavaScriptHandler(
                  handlerName: 'YzNotify',
                  callback: (args) async {
                    try {
                      final data = args.isNotEmpty ? args[0] : null;
                      if (data == null) return;
                      final Map<String, dynamic> m;
                      if (data is String) {
                        m = jsonDecode(data) as Map<String, dynamic>;
                      } else {
                        m = Map<String, dynamic>.from(data as Map);
                      }
                      await showSystemNotification(
                        (m['t'] ?? 'YzChat').toString(),
                        (m['b'] ?? '').toString(),
                        m['call'] == true,
                      );
                    } catch (e) {}
                  },
                );
              },
              onLoadStart: (controller, url) {
                if (mounted) setState(() => _loading = true);
              },
              onLoadStop: (controller, url) {
                if (mounted) setState(() => _loading = false);
              },
            ),
            if (_loading)
              const Center(child: CircularProgressIndicator()),
          ],
        ),
      ),
    );
  }
}
