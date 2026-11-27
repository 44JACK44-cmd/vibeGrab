import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/localization/app_localizations.dart';
import '../../../core/theme/app_animations.dart';
import '../../../services/browser_blocker_service.dart';
import '../../../services/browser_playback_service.dart';
import '../../downloads/controllers/downloads_controller.dart';
import '../../share/controllers/shared_download_controller.dart';
import '../../share/widgets/shared_download_sheet.dart';
import '../url_detector/browser_url_detector.dart';

/// Built-in general-purpose browser. Opens on a start page of brand shortcuts
/// (no site is auto-loaded), accepts any URL or free-text search, and downloads
/// any detected media page through the shared format sheet.
class BrowserView extends StatefulWidget {
  /// False while another bottom tab is visible. Android's back button must
  /// then leave the app instead of silently navigating the hidden WebView.
  final bool isActive;

  const BrowserView({super.key, this.isActive = true});

  @override
  State<BrowserView> createState() => _BrowserViewState();
}

/// A brand shortcut card on the browser start page.
class _BrowserSite {
  final String label;
  final String url;
  final List<Color> colors;
  final IconData icon;
  final String? glyph;

  const _BrowserSite(
    this.label,
    this.url,
    this.colors, {
    this.icon = Icons.language_rounded,
    this.glyph,
  });
}

class _BrowserViewState extends State<BrowserView>
    with WidgetsBindingObserver {
  InAppWebViewController? _web;
  String? _pendingUrl;
  final TextEditingController _urlBar = TextEditingController();
  final TextEditingController _homeSearch = TextEditingController();
  final FocusNode _urlFocus = FocusNode();
  final FocusNode _homeFocus = FocusNode();

  bool _showHome = true;
  bool _loading = false;
  double _progress = 0;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _desktopMode = true;
  String? _currentUrl;
  String? _loadError;

  // Desktop UA: mobile YouTube pushes the native app overlay and hides the
  // normal watch page inside WebViews; the desktop site behaves like PC.
  static const _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  /// Extensions that are a file, not a page. Clicking one downloads it with
  /// the normal download manager instead of replacing the page with bytes.
  static const _directFileExtensions = {
    'pdf', 'zip', 'rar', '7z', 'tar', 'gz', 'apk', 'exe', 'msi', 'dmg',
    'iso', 'torrent', 'epub', 'mobi', 'doc', 'docx', 'xls', 'xlsx', 'ppt',
    'pptx', 'txt', 'csv', 'json', 'xml',
    'mp3', 'm4a', 'aac', 'flac', 'wav', 'ogg', 'opus',
    'mp4', 'm4v', 'webm', 'mkv', 'mov', 'avi',
    'jpg', 'jpeg', 'png', 'webp', 'gif',
  };

  // Host-like token ending in a real TLD, so "1.5" or "version 2" fall through
  // to a web search instead of being forced into a URL.
  static final _hostLike = RegExp(
    r'^(?:[\w-]+\.)+[a-zA-Z]{2,}(?::\d+)?(?:[/?#]\S*)?$',
  );

  // Brand colors kept realistic so the tiles read as the real services.
  static const _sites = <_BrowserSite>[
    _BrowserSite(
      'YouTube',
      'https://www.youtube.com',
      [Color(0xFFFF0033), Color(0xFFB30000)],
      icon: Icons.play_circle_fill_rounded,
    ),
    _BrowserSite(
      'TikTok',
      'https://www.tiktok.com',
      [Color(0xFF141414), Color(0xFF2E2E2E)],
      icon: Icons.music_note_rounded,
    ),
    _BrowserSite(
      'Instagram',
      'https://www.instagram.com',
      [Color(0xFF833AB4), Color(0xFFE1306C)],
      icon: Icons.camera_alt_rounded,
    ),
    _BrowserSite(
      'Facebook',
      'https://m.facebook.com',
      [Color(0xFF1877F2), Color(0xFF0B5ED7)],
      icon: Icons.facebook,
    ),
    _BrowserSite(
      'X',
      'https://x.com',
      [Color(0xFF000000), Color(0xFF16181C)],
      glyph: 'X',
    ),
    _BrowserSite(
      'SoundCloud',
      'https://soundcloud.com',
      [Color(0xFFFF5500), Color(0xFFFF8A00)],
      icon: Icons.graphic_eq_rounded,
    ),
    _BrowserSite(
      'Vimeo',
      'https://vimeo.com',
      [Color(0xFF1AB7EA), Color(0xFF0F80B5)],
      icon: Icons.videocam_rounded,
    ),
    _BrowserSite(
      'Dailymotion',
      'https://www.dailymotion.com',
      [Color(0xFF0066DC), Color(0xFF0044A0)],
      icon: Icons.movie_rounded,
    ),
  ];

  @override
  void initState() {
    super.initState();
    _urlBar.addListener(_onUrlBarChanged);
    WidgetsBinding.instance.addObserver(this);
  }

  /// The app going away (screen off, app switch, notification shade) and the
  /// screen turning back on. Only a page that is actually playing holds the
  /// WebView visible; an idle page keeps the normal pause behaviour.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final playback = BrowserPlaybackService.instance;
    switch (state) {
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        unawaited(playback.onAppInactive());
        break;
      case AppLifecycleState.resumed:
        unawaited(playback.onAppResumed());
        break;
      case AppLifecycleState.detached:
        unawaited(playback.release());
        break;
    }
  }

  InAppWebViewSettings _settings() {
    return InAppWebViewSettings(
      javaScriptEnabled: true,
      // Real network filter: shouldInterceptRequest sees every sub-resource
      // before Chromium requests it.
      useShouldInterceptRequest: true,
      useShouldOverrideUrlLoading: true,
      useOnDownloadStart: true,
      // Keeps the WebView's window "visible" when VibeGrab is in the
      // background, so Chromium does not suspend the media pipeline.
      allowBackgroundAudioPlaying: true,
      mediaPlaybackRequiresUserGesture: false,
      supportMultipleWindows: true,
      userAgent: _desktopMode ? _desktopUa : null,
      domStorageEnabled: true,
      databaseEnabled: true,
      thirdPartyCookiesEnabled: true,
      cacheEnabled: true,
      transparentBackground: false,
      // A web page must not reach app-private files through file:// links.
      allowFileAccess: false,
      allowContentAccess: false,
      allowFileAccessFromFileURLs: false,
      allowUniversalAccessFromFileURLs: false,
      geolocationEnabled: false,
      safeBrowsingEnabled: true,
      mixedContentMode: MixedContentMode.MIXED_CONTENT_NEVER_ALLOW,
      isInspectable: kDebugMode,
      useHybridComposition: true,
    );
  }

  List<UserScript> _userScripts() {
    const time = UserScriptInjectionTime.AT_DOCUMENT_START;
    return [
      UserScript(
        source: BrowserBlockerService.instance.buildInjectionScript(),
        injectionTime: time,
        forMainFrameOnly: false,
      ),
      UserScript(
        source: BrowserPlaybackService.installScript,
        injectionTime: time,
        forMainFrameOnly: false,
      ),
    ];
  }

  void _onWebViewCreated(InAppWebViewController controller) {
    _web = controller;
    controller.addJavaScriptHandler(
      handlerName: BrowserPlaybackService.handlerName,
      callback: (args) {
        final data = args.isNotEmpty ? args.first : null;
        if (data is Map) {
          unawaited(BrowserPlaybackService.instance.onMediaState(
            playing: data['playing'] == true,
            ended: data['ended'] == true,
          ));
        }
        return null;
      },
    );
    BrowserPlaybackService.instance.attach(
      (source) async {
        await controller.evaluateJavascript(source: source);
      },
    );
    final pending = _pendingUrl;
    if (pending != null) {
      _pendingUrl = null;
      controller.loadUrl(urlRequest: URLRequest(url: WebUri(pending)));
    }
  }

  /// Network half of the blocker. A blocked host never receives the request:
  /// Chromium gets an empty 204 response instead. The decision (host, kind,
  /// layer, rule) is recorded for the diagnostic panel.
  Future<WebResourceResponse?> _interceptRequest(
    InAppWebViewController controller,
    WebResourceRequest request,
  ) async {
    final blocker = BrowserBlockerService.instance;
    final isMainFrame = request.isForMainFrame ?? false;
    final decision = blocker.decide(
      request.url.toString(),
      isMainFrame: isMainFrame,
      kind: BrowserBlockerService.kindFromHeaders(
        request.headers ?? const <String, String>{},
        isMainFrame: isMainFrame,
      ),
      pageHost: Uri.tryParse(_currentUrl ?? '')?.host,
    );
    blocker.reportDecision(decision);
    if (!decision.blocked) return null;
    return WebResourceResponse(
      contentType: 'text/plain',
      contentEncoding: 'utf-8',
      data: Uint8List(0),
      statusCode: 204,
      reasonPhrase: 'Blocked by VibeGrab (${decision.rule ?? decision.layer.name})',
    );
  }

  Future<NavigationActionPolicy?> _shouldOverrideUrlLoading(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    final url = action.request.url?.toString() ?? '';
    if (url.isEmpty) return NavigationActionPolicy.CANCEL;
    if (_isDirectFileUrl(url)) {
      _downloadFile(url);
      return NavigationActionPolicy.CANCEL;
    }
    // Only web pages load inside the WebView. A page cannot use an
    // intent://, file:// or content:// link to reach app-private data
    // or launch arbitrary components.
    final uri = Uri.tryParse(url);
    final scheme = uri?.scheme.toLowerCase();
    if (uri == null ||
        (scheme != 'http' && scheme != 'https' && scheme != 'about')) {
      return NavigationActionPolicy.CANCEL;
    }
    // Sign-in flows are allowed inside the WebView: a popup or redirect
    // to accounts.google.com etc. opens in the same browser tab rather
    // than exiting the app.
    if (_isGoogleSignInHost(uri.host)) {
      final loc = AppLocalizations.of(context);
      unawaited(_openInCustomTab(url, loc));
      return NavigationActionPolicy.CANCEL;
    }
    // Top-level navigation to a known ad host never opens a page.
    final blocker = BrowserBlockerService.instance;
    final decision = blocker.decide(
      url,
      isMainFrame: true,
      kind: ResourceKind.document,
      pageHost: Uri.tryParse(_currentUrl ?? '')?.host,
    );
    blocker.reportDecision(decision);
    if (decision.blocked) return NavigationActionPolicy.CANCEL;
    return NavigationActionPolicy.ALLOW;
  }

  void _onLoadStart(InAppWebViewController controller, WebUri? url) {
    final value = url?.toString() ?? '';
    if (value.isEmpty || value == 'about:blank') return;
    if (!mounted) return;
    setState(() {
      _loading = true;
      _loadError = null;
      _currentUrl = value;
      _syncUrlBar(value);
    });
  }

  Future<void> _onLoadStop(
      InAppWebViewController controller, WebUri? url) async {
    final canBack = await controller.canGoBack();
    final canForward = await controller.canGoForward();
    if (!mounted) return;
    final value = url?.toString();
    setState(() {
      _loading = false;
      if (value != null && value.isNotEmpty && value != 'about:blank') {
        _currentUrl = value;
        _syncUrlBar(value);
      }
      _canGoBack = canBack;
      _canGoForward = canForward;
    });
    // The document-start script already ran; this updates the live page
    // (rules changed while it was loading) and covers late DOM insertions.
    await _injectBlocker();
  }

  void _onProgressChanged(InAppWebViewController controller, int progress) {
    if (mounted) setState(() => _progress = progress / 100);
  }

  void _onReceivedError(
    InAppWebViewController controller,
    WebResourceRequest request,
    WebResourceError error,
  ) {
    // Sub-resource errors (ads, trackers) are not a broken page.
    if (request.isForMainFrame == false) return;
    if (!mounted) return;
    setState(() {
      _loading = false;
      _progress = 0;
      _loadError = error.description;
    });
  }

  void _onDownloadStartRequest(
    InAppWebViewController controller,
    DownloadStartRequest request,
  ) {
    final url = request.url.toString();
    if (!url.startsWith('http://') && !url.startsWith('https://')) return;
    _downloadFile(url);
  }

  void _onUpdateVisitedHistory(
    InAppWebViewController controller,
    WebUri? url,
    bool? isReload,
  ) {
    final value = url?.toString() ?? '';
    if (value.isEmpty || value == 'about:blank') return;
    if (!mounted) return;
    setState(() {
      _currentUrl = value;
      _syncUrlBar(value);
    });
    unawaited(_refreshHistoryState());
  }

  Future<void> _refreshHistoryState() async {
    final controller = _web;
    if (controller == null) return;
    final canBack = await controller.canGoBack();
    final canForward = await controller.canGoForward();
    if (!mounted) return;
    setState(() {
      _canGoBack = canBack;
      _canGoForward = canForward;
    });
  }

  /// Replaces the document-start scripts so the next page load uses the
  /// current blocker settings. The live page is updated by [_injectBlocker].
  Future<void> _refreshUserScripts() async {
    final controller = _web;
    if (controller == null) return;
    try {
      await controller.removeAllUserScripts();
      await controller.addUserScripts(userScripts: _userScripts());
    } catch (e) {
      debugPrint('[Browser] user script refresh failed: $e');
    }
  }

  void _onUrlBarChanged() {
    if (mounted) setState(() {});
  }

  /// The network block happens in [_interceptRequest]. This script is the
  /// cosmetic half: it removes leftover ad nodes and hides the usual ad
  /// containers. It is injected at document start and re-applied after every
  /// page load (and whenever the user changes the settings).
  Future<void> _injectBlocker({bool force = false}) async {
    final blocker = BrowserBlockerService.instance;
    if (!blocker.enabled && !force) return;
    final controller = _web;
    if (controller == null) return;
    try {
      await controller.evaluateJavascript(source: blocker.buildInjectionScript());
    } catch (e) {
      debugPrint('[Browser] blocker injection failed: $e');
    }
  }

  /// Google blocks sign-in inside WebViews ("disallowed_useragent") and
  /// shows "No puedes acceder". The supported mechanism is a Chrome Custom
  /// Tab: it stays inside the app task but runs in the system browser.
  static bool _isGoogleSignInHost(String host) {
    final h = host.toLowerCase();
    return h == 'accounts.google.com' ||
        h.endsWith('.accounts.google.com') ||
        h == 'accounts.youtube.com';
  }

  Future<void> _openInCustomTab(String url, AppLocalizations loc) async {
    final browser = ChromeSafariBrowser();
    try {
      await browser.open(url: WebUri(url));
      return;
    } catch (_) {}
    try {
      await launchUrl(Uri.parse(url),
          mode: LaunchMode.externalApplication);
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(loc.browserOpenFailed)),
      );
    }
  }

  /// InAppWebView: let any web platform open login popups inside the browser.
  /// A popup (sign-in, authorization) is navigated in the main view instead
  /// of creating new windows, so VibeGrab doesn't open the app repeatedly.
  Future<bool?> _onCreateWindow(
    InAppWebViewController controller,
    CreateWindowAction action,
  ) async {
    final url = action.request.url;
    if (url == null || url.toString().isEmpty) return false;
    final uri = Uri.tryParse(url.toString());
    if (uri == null) return false;
    if (uri.scheme.toLowerCase() != 'http' &&
        uri.scheme.toLowerCase() != 'https' &&
        uri.scheme.toLowerCase() != 'about') {
      return false;
    }
    if (_isGoogleSignInHost(uri.host)) {
      unawaited(_openInCustomTab(url.toString(), AppLocalizations.of(context)));
      return true;
    }
    try {
      _web?.loadUrl(urlRequest: URLRequest(url: url));
    } catch (_) {}
    return true;
  }

  void _syncUrlBar(String url) {
    if (_urlFocus.hasFocus) return;
    _urlBar.text = url;
  }

  bool _looksLikeUrl(String text) =>
      text.contains('://') ||
      (!text.contains(' ') && _hostLike.hasMatch(text));

  Uri? _resolveUri(String text) {
    if (_looksLikeUrl(text)) {
      final uri = Uri.tryParse(text.contains('://') ? text : 'https://$text');
      if (uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https')) {
        return uri;
      }
    }
    return Uri.parse(
      'https://www.google.com/search?q=${Uri.encodeQueryComponent(text)}',
    );
  }

  /// Accepts a URL or free text: a URL opens the site, anything else becomes a
  /// web search. This is what makes the tab a real browser, not a YouTube app.
  void _navigate(String input) {
    final text = input.trim();
    if (text.isEmpty) return;
    _urlFocus.unfocus();
    _homeFocus.unfocus();
    final uri = _resolveUri(text);
    if (uri == null) return;
    _homeSearch.clear();
    setState(() => _showHome = false);
    final controller = _web;
    if (controller == null) {
      _pendingUrl = uri.toString();
      return;
    }
    controller.loadUrl(urlRequest: URLRequest(url: WebUri(uri.toString())));
  }

  void _goHome() {
    _urlFocus.unfocus();
    _homeFocus.unfocus();
    setState(() => _showHome = true);
  }

  void _goBack() {
    if (_showHome) return;
    _web?.goBack();
  }

  /// Non-null when the current page is a downloadable media page.
  String? get _downloadable =>
      BrowserUrlDetector.downloadableUrl(_currentUrl ?? '');

  void _openDownloadSheet() {
    final url = _downloadable;
    if (url == null || !mounted) return;
    final controller = context.read<SharedDownloadController>();
    controller.analyzeUrl(url);
    SharedDownloadSheet.show(context, controller);
  }

  bool _isDirectFileUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme) return false;
    if (uri.scheme != 'http' && uri.scheme != 'https') return false;
    if (uri.pathSegments.isEmpty) return false;
    final name = uri.pathSegments.last;
    final dot = name.lastIndexOf('.');
    if (dot < 0 || dot == name.length - 1) return false;
    return _directFileExtensions.contains(
      name.substring(dot + 1).toLowerCase(),
    );
  }

  /// Downloads a link the page itself points at (pdf, zip, apk, plain media).
  /// The request is handled by the normal download manager: real progress,
  /// foreground notification and a file in the user's Downloads folder.
  void _downloadFile(String url) {
    if (!mounted) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    final loc = AppLocalizations.of(context);
    final rawName = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
    final name = Uri.decodeComponent(rawName);
    final dot = name.lastIndexOf('.');
    final ext = dot >= 0 ? name.substring(dot + 1).toLowerCase() : 'bin';
    final title = dot > 0 ? name.substring(0, dot) : name;
    context.read<DownloadsController>().addDirectFileDownload(
          url: url,
          title: title.isEmpty ? 'download' : title,
          fileExt: ext,
        );
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(loc.browserDownloadStarted)),
    );
  }

  void _stopLoading() {
    _web?.stopLoading();
    if (mounted) {
      setState(() {
        _loading = false;
        _progress = 0;
      });
    }
  }

  Future<void> _toggleDesktopMode() async {
    final next = !_desktopMode;
    setState(() => _desktopMode = next);
    final controller = _web;
    if (controller == null) return;
    try {
      final userAgent = next
          ? _desktopUa
          : await InAppWebViewController.getDefaultUserAgent();
      await controller
          .setSettings(settings: InAppWebViewSettings(userAgent: userAgent));
      if (!_showHome) await controller.reload();
    } catch (e) {
      debugPrint('[Browser] user agent change failed: $e');
    }
  }

  Future<void> _clearBrowsingData() async {
    final loc = AppLocalizations.of(context);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(loc.browserClearData),
        content: Text(loc.browserClearDataConfirm),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(loc.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(loc.delete),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await InAppWebViewController.clearAllCache();
      await CookieManager.instance().deleteAllCookies();
      await WebStorageManager.instance().deleteAllData();
    } catch (e) {
      debugPrint('[Browser] clear data failed: $e');
    }
    if (!mounted) return;
    _urlBar.clear();
    _web?.loadUrl(urlRequest: URLRequest(url: WebUri('about:blank')));
    _goHome();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    final playback = BrowserPlaybackService.instance;
    // Drop the JS bridge first: the platform view is going away, so there is
    // nothing left to evaluate. The service and the hold flag are cleared
    // regardless.
    playback.detach();
    unawaited(playback.release());
    _urlBar.removeListener(_onUrlBarChanged);
    _urlBar.dispose();
    _homeSearch.dispose();
    _urlFocus.dispose();
    _homeFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context);
    final cs = Theme.of(context).colorScheme;
    final downloadable = _showHome ? null : _downloadable;
    final interceptBack = widget.isActive && !_showHome && _canGoBack;

    return PopScope(
      canPop: !interceptBack,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && widget.isActive && !_showHome && _canGoBack) {
          _web?.goBack();
        }
      },
      child: Stack(
      children: [
        SafeArea(
          top: true,
          bottom: false,
          child: Column(
          children: [
            _buildToolbar(cs, loc),
            if (_loading && !_showHome)
              LinearProgressIndicator(
                value: _progress > 0 ? _progress : null,
                minHeight: 2,
              ),
            if (_loadError != null && !_showHome)
              _buildErrorBanner(cs, loc),
            Expanded(
              child: Stack(
                children: [
                  // Keep the WebView mounted behind the start page so the open
                  // tab is preserved when returning from a shortcut.
                  Positioned.fill(child: _buildWebView()),
                  if (_showHome) _buildHome(context, loc, cs),
                ],
              ),
            ),
          ],
          ),
        ),
        Positioned(
          right: 16,
          bottom: 16,
          child: AnimatedSlide(
            duration: AppDurations.normal,
            curve: AppCurves.easeOut,
            offset: downloadable != null ? Offset.zero : const Offset(0, 1.5),
            child: AnimatedOpacity(
              opacity: downloadable != null ? 1 : 0,
              duration: AppDurations.normal,
              child: FloatingActionButton.extended(
                onPressed: downloadable != null ? _openDownloadSheet : null,
                icon: const Icon(Icons.download_rounded),
                label: Text(loc.shareDownload),
              ),
            ),
          ),
        ),
      ],
      ),
    );
  }

  Widget _buildWebView() {
    return InAppWebView(
      initialUrlRequest: URLRequest(url: WebUri('about:blank')),
      initialSettings: _settings(),
      initialUserScripts: UnmodifiableListView(_userScripts()),
      onWebViewCreated: _onWebViewCreated,
      shouldInterceptRequest: _interceptRequest,
      shouldOverrideUrlLoading: _shouldOverrideUrlLoading,
      onLoadStart: _onLoadStart,
      onLoadStop: _onLoadStop,
      onProgressChanged: _onProgressChanged,
      onReceivedError: _onReceivedError,
      onDownloadStartRequest: _onDownloadStartRequest,
      onUpdateVisitedHistory: _onUpdateVisitedHistory,
      onCreateWindow: _onCreateWindow,
    );
  }

  Widget _buildErrorBanner(ColorScheme cs, AppLocalizations loc) {
    return Material(
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
        child: Row(
          children: [
            Icon(Icons.error_outline_rounded,
                size: 18, color: cs.onErrorContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '${loc.browserLoadError}: ${_loadError ?? ''}',
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: cs.onErrorContainer),
              ),
            ),
            TextButton(
              onPressed: () {
                final url = _currentUrl;
                if (url == null) return;
                setState(() => _loadError = null);
                _web?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
              },
              child: Text(loc.retry),
            ),
          ],
        ),
      ),
    );
  }

  Widget _iconBtn(
    IconData icon, {
    VoidCallback? onPressed,
    String? tooltip,
  }) {
    return IconButton(
      icon: Icon(icon, size: 20),
      onPressed: onPressed,
      tooltip: tooltip,
      padding: EdgeInsets.zero,
      constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
      visualDensity: VisualDensity.compact,
    );
  }

  /// Discreet blocker indicator: the shield changes when the filter is off
  /// and shows how many requests it stopped.
  Widget _buildBlockerButton(ColorScheme cs, AppLocalizations loc) {
    return ListenableBuilder(
      listenable: BrowserBlockerService.instance,
      builder: (context, _) {
        final blocker = BrowserBlockerService.instance;
        final active = blocker.enabled;
        final count = blocker.blockedCount;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            _iconBtn(
              active ? Icons.shield : Icons.shield_outlined,
              tooltip: loc.browserBlocker,
              onPressed: () => _showBlockerSheet(),
            ),
            if (active && count > 0)
              Positioned(
                right: 0,
                top: 0,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: cs.primary,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '$count',
                    style: const TextStyle(
                        color: Colors.white, fontSize: 9, height: 1.1),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Future<void> _showBlockerSheet() async {
    final loc = AppLocalizations.of(context);
    final blocker = BrowserBlockerService.instance;
    await showModalBottomSheet(
      context: context,
      builder: (ctx) {
        return ListenableBuilder(
          listenable: blocker,
          builder: (ctx, _) {
            final cs = Theme.of(ctx).colorScheme;
            final host = Uri.tryParse(_currentUrl ?? '')?.host ?? '';
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
                child: SingleChildScrollView(
                  child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Icon(blocker.enabled
                            ? Icons.shield
                            : Icons.shield_outlined),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(loc.browserBlocker,
                              style: const TextStyle(
                                  fontSize: 17, fontWeight: FontWeight.w700)),
                        ),
                        Switch(
                          value: blocker.enabled,
                          onChanged: (v) async {
                            await blocker.setEnabled(v);
                            // Update the live page (ENABLED flag, CSS) and the
                            // document-start script used by the next load.
                            await _refreshUserScripts();
                            await _injectBlocker(force: true);
                          },
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    Text(
                      blocker.enabled
                          ? loc.browserBlockerEnabled
                          : loc.browserBlockerDisabled,
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '${loc.browserBlockerBlockedCount}: ${blocker.blockedCount}',
                      style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: blocker.strict,
                      title: Text(loc.browserBlockerStrict,
                          style: const TextStyle(fontSize: 13)),
                      subtitle: Text(
                        loc.browserBlockerStrictHint,
                        style: TextStyle(
                            color: cs.onSurfaceVariant, fontSize: 11),
                      ),
                      onChanged: (v) async {
                        await blocker.setStrict(v);
                        await _refreshUserScripts();
                        await _injectBlocker(force: true);
                      },
                    ),
                    const SizedBox(height: 4),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      childrenPadding: EdgeInsets.zero,
                      title: Text(
                        loc.browserBlockerDiagnostics,
                        style: const TextStyle(
                            fontSize: 13, fontWeight: FontWeight.w600),
                      ),
                      children: [
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerHighest
                                .withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: SelectableText(
                            blocker.diagnosticsReport(limit: 25),
                            style: const TextStyle(
                                fontSize: 10, fontFamily: 'monospace'),
                          ),
                        ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: TextButton(
                            onPressed: blocker.clearDiagnostics,
                            child: Text(loc.browserBlockerClearDiagnostics),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (host.isNotEmpty)
                      OutlinedButton.icon(
                        onPressed: () async {
                          await blocker.allowHost(host);
                          await _refreshUserScripts();
                          await _injectBlocker(force: true);
                          if (ctx.mounted) Navigator.pop(ctx);
                        },
                        icon: const Icon(Icons.add_link, size: 18),
                        label: Text('${loc.browserBlockerAllowSite}: $host'),
                      ),
                    const SizedBox(height: 12),
                    Text(
                      loc.browserBlockerExceptions,
                      style: const TextStyle(
                          fontSize: 13, fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(height: 6),
                    if (blocker.allowedHosts.isEmpty)
                      Text(
                        loc.browserBlockerNoExceptions,
                        style: TextStyle(
                            color: cs.onSurfaceVariant, fontSize: 12),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 160),
                        child: ListView(
                          shrinkWrap: true,
                          children: blocker.allowedHosts.map((h) {
                            return ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              title: Text(h, style: const TextStyle(fontSize: 13)),
                              trailing: IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                onPressed: () => blocker.disallowHost(h),
                              ),
                            );
                          }).toList(),
                        ),
                      ),
                  ],
                ),
                  ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildToolbar(ColorScheme cs, AppLocalizations loc) {    return Material(
      color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        child: Row(
          children: [
            _iconBtn(
              Icons.arrow_back_rounded,
              tooltip: loc.back,
              onPressed: _canGoBack ? _goBack : null,
            ),
            _iconBtn(
              Icons.arrow_forward_rounded,
              onPressed: _canGoForward ? () => _web?.goForward() : null,
            ),
            _iconBtn(
              Icons.home_rounded,
              tooltip: loc.navHome,
              onPressed: _showHome ? null : _goHome,
            ),
            const SizedBox(width: 2),
            Expanded(
              child: TextField(
                controller: _urlBar,
                focusNode: _urlFocus,
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.go,
                onSubmitted: _navigate,
                style: const TextStyle(fontSize: 13),
                decoration: InputDecoration(
                  hintText: loc.browserUrlHint,
                  hintStyle: TextStyle(
                    fontSize: 13,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.6),
                  ),
                  prefixIcon: Icon(Icons.search_rounded,
                      size: 18, color: cs.onSurfaceVariant),
                  suffixIcon: _urlBar.text.isEmpty
                      ? null
                      : IconButton(
                          icon: Icon(Icons.clear_rounded,
                              size: 16, color: cs.onSurfaceVariant),
                          onPressed: () {
                            _urlBar.clear();
                            setState(() {});
                          },
                        ),
                  isDense: true,
                  filled: true,
                  fillColor: cs.surfaceContainerHighest,
                  contentPadding:
                      const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 2),
            _buildBlockerButton(cs, loc),
            _iconBtn(
              _loading ? Icons.close_rounded : Icons.refresh_rounded,
              tooltip: _loading ? loc.browserStop : loc.retry,
              onPressed: _showHome
                  ? null
                  : (_loading ? _stopLoading : () => _web?.reload()),
            ),
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_vert_rounded, size: 20),
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
              onSelected: (action) async {
                switch (action) {
                  case 'home':
                    _goHome();
                    break;
                  case 'external':
                    final url = _currentUrl;
                    if (url != null) {
                      final opened = await launchUrl(Uri.parse(url),
                          mode: LaunchMode.externalApplication);
                      if (!opened && mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(loc.browserOpenFailed)),
                        );
                      }
                    }
                    break;
                  case 'desktop':
                    await _toggleDesktopMode();
                    break;
                  case 'clear':
                    await _clearBrowsingData();
                    break;
                }
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'home',
                  child: Row(children: [
                    const Icon(Icons.home_outlined, size: 18),
                    const SizedBox(width: 10),
                    Text(loc.navHome),
                  ]),
                ),
                PopupMenuItem(
                  value: 'external',
                  child: Row(children: [
                    const Icon(Icons.open_in_new_rounded, size: 18),
                    const SizedBox(width: 10),
                    Text(loc.browserOpenExternal),
                  ]),
                ),
                PopupMenuItem(
                  value: 'desktop',
                  child: Row(children: [
                    Icon(
                      _desktopMode
                          ? Icons.check_box_rounded
                          : Icons.check_box_outline_blank_rounded,
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Text(loc.browserDesktopSite),
                  ]),
                ),
                PopupMenuItem(
                  value: 'clear',
                  child: Row(children: [
                    const Icon(Icons.cleaning_services_outlined, size: 18),
                    const SizedBox(width: 10),
                    Text(loc.browserClearData),
                  ]),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHome(BuildContext context, AppLocalizations loc, ColorScheme cs) {
    final tt = Theme.of(context).textTheme;
    return Material(
      color: cs.surface,
      child: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 28),
          children: [
            Row(
              children: [
                Container(
                  width: 44,
                  height: 44,
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF7C4DFF), Color(0xFF448AFF)],
                    ),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: const Icon(Icons.explore_rounded,
                      color: Colors.white, size: 25),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        loc.navBrowser,
                        style: tt.titleLarge?.copyWith(
                          fontWeight: FontWeight.w700,
                          letterSpacing: -0.3,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        loc.browserTagline,
                        style: tt.bodySmall
                            ?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            _buildSearchField(cs, loc),
            const SizedBox(height: 24),
            Text(
              loc.browserPopularSites.toUpperCase(),
              style: tt.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.1,
              ),
            ),
            const SizedBox(height: 12),
            GridView.count(
              crossAxisCount: 4,
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              crossAxisSpacing: 10,
              mainAxisSpacing: 10,
              childAspectRatio: 0.82,
              children: [
                for (final site in _sites) _buildSiteCard(context, site),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSearchField(ColorScheme cs, AppLocalizations loc) {
    return TextField(
      controller: _homeSearch,
      focusNode: _homeFocus,
      keyboardType: TextInputType.webSearch,
      textInputAction: TextInputAction.search,
      onSubmitted: _navigate,
      style: const TextStyle(fontSize: 14.5),
      decoration: InputDecoration(
        hintText: loc.browserUrlHint,
        hintStyle: TextStyle(
          color: cs.onSurfaceVariant.withValues(alpha: 0.6),
        ),
        prefixIcon: Icon(Icons.search_rounded,
            size: 20, color: cs.onSurfaceVariant),
        suffixIcon: IconButton(
          icon: Icon(Icons.arrow_forward_rounded, size: 18, color: cs.primary),
          onPressed: () => _navigate(_homeSearch.text),
        ),
        filled: true,
        fillColor: cs.surfaceContainerHighest,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(16),
          borderSide: BorderSide.none,
        ),
      ),
    );
  }

  Widget _buildSiteCard(BuildContext context, _BrowserSite site) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _navigate(site.url),
        child: Ink(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: site.colors,
            ),
            borderRadius: BorderRadius.circular(16),
            boxShadow: [
              BoxShadow(
                color: site.colors.first.withValues(alpha: 0.32),
                blurRadius: 10,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Container(
                width: 34,
                height: 34,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.18),
                  shape: BoxShape.circle,
                ),
                child: site.glyph != null
                    ? Text(
                        site.glyph!,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          height: 1,
                          fontWeight: FontWeight.w800,
                        ),
                      )
                    : Icon(site.icon, color: Colors.white, size: 20),
              ),
              const SizedBox(height: 8),
              Text(
                site.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
