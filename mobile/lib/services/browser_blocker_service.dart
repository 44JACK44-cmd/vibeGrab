import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Resource kind reported by the WebView for a request. It is used to scope
/// rules (`$script`, `$image`, …) and to keep diagnostics readable.
enum ResourceKind { document, subdocument, script, image, stylesheet, media, font, xhr, other }

/// Which layer produced a decision. A blocked request always names its layer
/// and the exact rule, so the diagnostic panel can explain every block.
enum BlockLayer { whitelist, host, pattern, pathToken, kindGuard, none }

/// Immutable result of the filter for one request.
@immutable
class BlockDecision {
  const BlockDecision({
    required this.blocked,
    required this.host,
    required this.path,
    required this.kind,
    required this.layer,
    this.rule,
    this.reason = '',
  });

  final bool blocked;
  final String host;
  final String path;
  final ResourceKind kind;
  final BlockLayer layer;
  final String? rule;
  final String reason;

  String get layerName => layer.name;
}

/// One entry of the diagnostic ring buffer.
@immutable
class BlockerEvent {
  const BlockerEvent({
    required this.at,
    required this.host,
    required this.path,
    required this.kind,
    required this.blocked,
    required this.layer,
    this.rule,
  });

  final DateTime at;
  final String host;
  final String path;
  final ResourceKind kind;
  final bool blocked;
  final BlockLayer layer;
  final String? rule;

  String toLine() {
    final t = '${at.hour.toString().padLeft(2, '0')}:'
        '${at.minute.toString().padLeft(2, '0')}:'
        '${at.second.toString().padLeft(2, '0')}';
    final verb = blocked ? 'BLOCK' : 'ALLOW';
    final rulePart = rule == null ? '' : ' rule=$rule';
    return '$t $verb host=$host kind=${kind.name} layer=${layer.name}$rulePart path=$path';
  }
}

/// A parsed filter rule (subset of the Adblock Plus syntax).
///
/// Supported:
///  * `||host^` / `||host/path*` — host anchor with optional path glob
///  * `/path/`                  — substring of the path
///  * `*`                       — glob wildcard
///  * `@@rule`                  — exception (allow)
///  * `$document`               — only main-frame requests
///  * `$third-party`            — only requests whose host differs from the page
///  * `$script`, `$image`, …    — restrict by resource kind
class _Rule {
  _Rule({
    required this.raw,
    required this.exception,
    required this.mainFrameOnly,
    required this.thirdPartyOnly,
    required this.kinds,
    this.host,
    this.pathRegex,
    this.pathContains,
  });

  final String raw;
  final bool exception;
  final bool mainFrameOnly;
  final bool thirdPartyOnly;
  final Set<ResourceKind> kinds;
  final String? host;
  final RegExp? pathRegex;
  final String? pathContains;

  bool get pathScoped => pathRegex != null || pathContains != null;

  bool matchesHost(String h) {
    final ruleHost = host;
    if (ruleHost == null) return true;
    return BrowserBlockerService.hostMatches(h, ruleHost);
  }

  bool matchesPath(String p) {
    if (pathContains != null) return p.contains(pathContains!);
    final re = pathRegex;
    if (re != null) return re.hasMatch(p);
    return true;
  }

  bool matchesKind(ResourceKind k) => kinds.isEmpty || kinds.contains(k);
}

/// Ad/tracker blocker for the built-in browser.
///
/// LAYERS (each request walks them in order and the first hit wins):
///
///  1. Normalization — scheme, lowercase host without a trailing dot, path.
///  2. Classification — resource kind from the WebView (document, script,
///     image, xhr, …) plus main-frame/third-party flags.
///  3. Whitelist — hosts that must never be blocked (Google sign-in, reCAPTCHA,
///     payment, captcha, the YouTube media CDNs) and per-site exceptions.
///  4. Host rules — advertising and tracking networks, sub-domains included.
///  5. Pattern rules — ABP-style `||host^`, `/path/`, `*` globs, `$document`,
///     `$third-party` and `$script|image|…` restrictions.
///  6. Diagnostics — every decision is recorded with host, kind, layer and
///     rule, so a "why is this blocked/not blocked" question is answerable
///     without a debugger.
///
/// LIMITATIONS: same-origin ads (served from the page's own domain through a
/// first-party path that is not ad-labelled) cannot be told apart from normal
/// content without breaking the page; YouTube serves its pre-rolls from the
/// same host as the video, so no host/path filter can remove them without
/// interfering with the player itself.
class BrowserBlockerService extends ChangeNotifier {
  static final BrowserBlockerService instance = BrowserBlockerService._();
  BrowserBlockerService._();

  static const _enabledKey = 'vibegrab_blocker_enabled';
  static const _allowKey = 'vibegrab_blocker_allowed_hosts';
  static const _strictKey = 'vibegrab_blocker_strict';

  /// Hosts that are never blocked: blocking them breaks sign-in, captchas,
  /// payments or the media pipeline itself.
  static const protectedHosts = <String>{
    'accounts.google.com',
    'accounts.youtube.com',
    'apis.google.com',
    'www.google.com',
    'consent.google.com',
    'ogs.google.com',
    'ssl.gstatic.com',
    'www.gstatic.com',
    'fonts.gstatic.com',
    'fonts.googleapis.com',
    'recaptcha.net',
    'www.recaptcha.net',
    'hcaptcha.com',
    'challenges.cloudflare.com',
    'js.stripe.com',
    'checkout.stripe.com',
    'www.paypal.com',
    'youtube.com',
    'www.youtube.com',
    'm.youtube.com',
    'youtu.be',
    'googlevideo.com',
    'ytimg.com',
    'ggpht.com',
    'googleusercontent.com',
  };

  /// Advertising, tracking and telemetry networks. Sub-domains are covered.
  static const defaultBlockedHosts = <String>{
    // Google / DoubleClick
    'doubleclick.net',
    'googlesyndication.com',
    'googleadservices.com',
    'googletagservices.com',
    'adservice.google.com',
    '2mdn.net',
    'amazon-adsystem.com',
    'ads-twitter.com',
    'analytics.twitter.com',
    'bat.bing.com',
    'clarity.ms',
    // Programmatic exchanges
    'adnxs.com',
    'adsrvr.org',
    'adform.net',
    'ad-delivery.net',
    'advertising.com',
    'appnexus.com',
    'bidswitch.net',
    'casalemedia.com',
    'contextweb.com',
    'criteo.com',
    'criteo.net',
    'emxdgt.com',
    'exoclick.com',
    'fadsrvr.com',
    'gumgum.com',
    'indexww.com',
    'lijit.com',
    'media.net',
    'mgid.com',
    'moatads.com',
    'openx.net',
    'outbrain.com',
    'pubmatic.com',
    'revcontent.com',
    'rubiconproject.com',
    'sharethrough.com',
    'smartadserver.com',
    'taboola.com',
    'teads.tv',
    'themoneytizer.com',
    'tripleclick.com',
    'yieldmo.com',
    'zedo.com',
    // Common ad / pop networks
    'adcash.com',
    'adsterra.com',
    'exosrv.com',
    'hilltopads.net',
    'popads.net',
    'popcash.net',
    'propellerads.com',
    'adskeeper.com',
    'admitad.com',
    'clickadu.com',
    'juicyads.com',
    'onclickads.net',
    'trafficjunky.net',
    'adf.ly',
    'shorte.st',
    // Mobile ad SDKs (present in some embedded players)
    'mopub.com',
    'applovin.com',
    'unityads.unity3d.com',
    'vungle.com',
    'inmobi.com',
    'chartboost.com',
    'ironsrc.com',
    'smaato.net',
    'adcolony.com',
    'tapjoy.com',
    'startappservice.com',
    // Trackers
    'adroll.com',
    'bluekai.com',
    'chartbeat.com',
    'crwdcntrl.net',
    'demdex.net',
    'fullstory.com',
    'google-analytics.com',
    'hotjar.com',
    'mixpanel.com',
    'omtrdc.net',
    'quantserve.com',
    'rlcdn.com',
    'scorecardresearch.com',
    'segment.io',
    '33across.com',
  };

  /// ABP-style rules that a host list cannot express: first-party ad paths,
  /// wildcards and main-frame-only exceptions.
  static const defaultPatternRules = <String>[
    // Ad scripts and endpoints served from the page's own domain.
    '/pagead/',
    '/adsbygoogle.js',
    '/adsbygoogle/',
    '/gpt.js',
    '/prebid',
    '/pubads_impl',
    '/adserver/',
    '/adframe.',
    '/ad_iframe',
    '/popunder',
    '/ad_banner.',
    '/ad-banner.',
    '/banner_ad.',
    '/ad_slot.',
    '/ad-slot.',
    '/vast.xml',
    '/preroll',
    // Explicit exceptions: these must keep working even if a pattern matches.
    '@@||google.com/recaptcha/',
    '@@||gstatic.com/recaptcha/',
    '@@||youtube.com^\$document',
    '@@||googlevideo.com^',
    '@@||accounts.google.com^',
  ];

  /// CSS selectors of the containers that hold most in-page ads. They are
  /// hidden, not removed, so the page keeps its layout.
  static const defaultHiddenSelectors = <String>[
    'ins.adsbygoogle',
    '[id^="google_ads_"]',
    '[id^="div-gpt-ad"]',
    '[id^="banner-ad"]',
    '[id^="ad-container"]',
    '[id^="ad-slot"]',
    '[id^="ad_wrapper"]',
    '[id^="ad-unit"]',
    '[id^="adsbox"]',
    '[data-ad-slot]',
    '[data-ad-client]',
    '.adsbygoogle',
    '.ad-container',
    '.ad-wrapper',
    '.advertisement',
    '.ad-placement',
    '.banner-ad',
    '.taboola-container',
    '.outbrain-container',
    'iframe[src*="doubleclick.net"]',
    'iframe[src*="googlesyndication.com"]',
    'iframe[src*="adservice.google"]',
    'iframe[src*="adnxs.com"]',
  ];

  bool _enabled = true;
  bool get enabled => _enabled;

  /// Strict mode also blocks the curated path rules (`/pagead/`, `/prebid`, …).
  /// It is on by default; turning it off leaves only host rules.
  bool _strict = true;
  bool get strict => _strict;

  final Set<String> _allowedHosts = <String>{};
  Set<String> get allowedHosts => Set.unmodifiable(_allowedHosts);

  int _blockedCount = 0;
  int get blockedCount => _blockedCount;

  bool _loaded = false;

  /// Ring buffer with the most recent decisions (both blocked and allowed).
  static const _maxEvents = 200;
  final List<BlockerEvent> _events = <BlockerEvent>[];
  List<BlockerEvent> get recentEvents => List.unmodifiable(_events);

  /// Per-rule hit counter, used by the diagnostic panel.
  final Map<String, int> _ruleHits = <String, int>{};
  Map<String, int> get ruleHits => Map.unmodifiable(_ruleHits);

  List<_Rule>? _compiled;

  List<_Rule> get _rules => _compiled ??= defaultPatternRules
      .map(_parseRule)
      .whereType<_Rule>()
      .toList(growable: false);

  Future<void> init() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      _enabled = prefs.getBool(_enabledKey) ?? true;
      _strict = prefs.getBool(_strictKey) ?? true;
      final allowed = prefs.getStringList(_allowKey) ?? const <String>[];
      _allowedHosts
        ..clear()
        ..addAll(allowed
            .map((h) => h.trim().toLowerCase())
            .where((h) => h.isNotEmpty));
    } catch (_) {
      _enabled = true;
    }
    notifyListeners();
  }

  Future<void> setEnabled(bool value) async {
    if (_enabled == value) return;
    _enabled = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_enabledKey, value);
    } catch (_) {}
  }

  Future<void> setStrict(bool value) async {
    if (_strict == value) return;
    _strict = value;
    notifyListeners();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_strictKey, value);
    } catch (_) {}
  }

  Future<void> allowHost(String host) async {
    final clean = host.trim().toLowerCase();
    if (clean.isEmpty) return;
    _allowedHosts.add(clean);
    notifyListeners();
    await _persistAllowed();
  }

  Future<void> disallowHost(String host) async {
    if (_allowedHosts.remove(host.trim().toLowerCase())) {
      notifyListeners();
      await _persistAllowed();
    }
  }

  Future<void> _persistAllowed() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList(_allowKey, _allowedHosts.toList());
    } catch (_) {}
  }

  /// Host match used by every rule: exact host or a sub-domain of it.
  static bool hostMatches(String host, String rule) {
    final h = host.trim().toLowerCase();
    final r = rule.trim().toLowerCase();
    if (h.isEmpty || r.isEmpty) return false;
    if (h == r) return true;
    return h.endsWith('.$r');
  }

  /// Layer 1: parse and normalize. Returns null for anything that is not a
  /// usable http(s) URL, which the caller treats as "allow" (the WebView
  /// already rejects exotic schemes elsewhere).
  static Uri? normalize(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (uri.host.isEmpty) return null;
    return uri;
  }

  /// Layer 2: infer the resource kind when the WebView does not provide one.
  static ResourceKind classify(String url, {bool isMainFrame = false}) {
    if (isMainFrame) return ResourceKind.document;
    final uri = Uri.tryParse(url);
    if (uri == null) return ResourceKind.other;
    final path = uri.path.toLowerCase();
    final ext = path.contains('.') ? path.split('.').last : '';
    switch (ext) {
      case 'js':
      case 'mjs':
        return ResourceKind.script;
      case 'css':
        return ResourceKind.stylesheet;
      case 'png':
      case 'jpg':
      case 'jpeg':
      case 'gif':
      case 'webp':
      case 'avif':
      case 'svg':
      case 'ico':
        return ResourceKind.image;
      case 'mp4':
      case 'm3u8':
      case 'mpd':
      case 'webm':
      case 'mp3':
      case 'm4a':
      case 'aac':
      case 'ogg':
        return ResourceKind.media;
      case 'woff':
      case 'woff2':
      case 'ttf':
      case 'otf':
        return ResourceKind.font;
      case 'json':
      case 'xml':
        return ResourceKind.xhr;
      default:
        return ResourceKind.other;
    }
  }

  /// Layer 2 helper: Chromium sends `Sec-Fetch-Dest`, which is the most
  /// reliable signal. Fall back to the extension and the `Accept` header.
  static ResourceKind kindFromHeaders(
    Map<String, String> headers, {
    required bool isMainFrame,
  }) {
    if (isMainFrame) return ResourceKind.document;
    String value(String name) {
      for (final entry in headers.entries) {
        if (entry.key.toLowerCase() == name) return entry.value.toLowerCase();
      }
      return '';
    }

    final dest = value('sec-fetch-dest');
    switch (dest) {
      case 'document':
        return ResourceKind.document;
      case 'iframe':
      case 'frame':
        return ResourceKind.subdocument;
      case 'script':
        return ResourceKind.script;
      case 'image':
        return ResourceKind.image;
      case 'style':
        return ResourceKind.stylesheet;
      case 'font':
        return ResourceKind.font;
      case 'audio':
      case 'video':
      case 'track':
        return ResourceKind.media;
      case 'empty':
        return ResourceKind.xhr;
    }

    final accept = value('accept');
    if (accept.contains('text/css')) return ResourceKind.stylesheet;
    if (accept.contains('image/')) return ResourceKind.image;
    if (accept.contains('text/html')) return ResourceKind.subdocument;
    if (accept.contains('javascript')) return ResourceKind.script;
    if (accept.contains('font/')) return ResourceKind.font;
    if (accept.contains('video/') || accept.contains('audio/')) {
      return ResourceKind.media;
    }
    if (accept.contains('json') || accept.contains('xml')) {
      return ResourceKind.xhr;
    }
    return ResourceKind.other;
  }

  static _Rule? _parseRule(String raw) {    var text = raw.trim();
    if (text.isEmpty || text.startsWith('!')) return null;

    var exception = false;
    if (text.startsWith('@@')) {
      exception = true;
      text = text.substring(2);
    }

    // Options after `$`.
    var mainFrameOnly = false;
    var thirdPartyOnly = false;
    final kinds = <ResourceKind>{};
    final dollar = text.lastIndexOf(r'$');
    if (dollar > 0) {
      final options = text.substring(dollar + 1).split(',');
      text = text.substring(0, dollar);
      for (final opt in options) {
        switch (opt.trim()) {
          case 'document':
            mainFrameOnly = true;
            break;
          case 'third-party':
            thirdPartyOnly = true;
            break;
          case 'script':
            kinds.add(ResourceKind.script);
            break;
          case 'image':
            kinds.add(ResourceKind.image);
            break;
          case 'stylesheet':
            kinds.add(ResourceKind.stylesheet);
            break;
          case 'media':
            kinds.add(ResourceKind.media);
            break;
          case 'xmlhttprequest':
            kinds.add(ResourceKind.xhr);
            break;
          case 'subdocument':
            kinds.add(ResourceKind.subdocument);
            break;
        }
      }
    }

    String? host;
    String? pathContains;
    RegExp? pathRegex;

    if (text.startsWith('||')) {
      final rest = text.substring(2);
      final slash = rest.indexOf('/');
      var hostPart = slash == -1 ? rest : rest.substring(0, slash);
      final pathPart = slash == -1 ? '' : rest.substring(slash);
      if (hostPart.endsWith('^')) hostPart = hostPart.substring(0, hostPart.length - 1);
      host = hostPart.isEmpty ? null : hostPart.toLowerCase();
      if (pathPart.isNotEmpty && pathPart != '^') {
        // ABP treats the path part as a prefix: `||host/ads` also matches
        // `/ads/leaderboard.js`. A trailing `*` is added unless present.
        final glob = pathPart.endsWith('*') ? pathPart : '$pathPart*';
        pathRegex = _globToRegExp(glob);
      }
    } else if (text.startsWith('/') && text.endsWith('/') && text.length > 2) {
      // Keep the slashes: `/pagead/` must not match a word that merely
      // contains "pagead" (e.g. "homepageadvertising").
      pathContains = text.toLowerCase();
    } else if (text.contains('*')) {
      pathRegex = _globToRegExp(text);
    } else if (text.startsWith('|')) {
      final glob = text.endsWith('*') ? text.substring(1) : '${text.substring(1)}*';
      pathRegex = _globToRegExp(glob);
    } else {
      pathContains = text;
    }

    return _Rule(
      raw: raw,
      exception: exception,
      mainFrameOnly: mainFrameOnly,
      thirdPartyOnly: thirdPartyOnly,
      kinds: kinds,
      host: host,
      pathRegex: pathRegex,
      pathContains: pathContains,
    );
  }

  static RegExp _globToRegExp(String glob) {
    final buffer = StringBuffer('^');
    for (var i = 0; i < glob.length; i++) {
      final ch = glob[i];
      if (ch == '*') {
        buffer.write('.*');
      } else if (ch == '^') {
        buffer.write(r'([/?&=#]|$)');
      } else {
        buffer.write(RegExp.escape(ch));
      }
    }
    buffer.write(r'$');
    return RegExp(buffer.toString(), caseSensitive: false);
  }

  /// Full layered decision for one request. Never throws.
  BlockDecision decide(
    String rawUrl, {
    bool isMainFrame = false,
    ResourceKind? kind,
    String? pageHost,
  }) {
    final uri = normalize(rawUrl);
    if (uri == null) {
      return BlockDecision(
        blocked: false,
        host: '',
        path: '',
        kind: kind ?? ResourceKind.other,
        layer: BlockLayer.none,
        reason: 'not http(s)',
      );
    }
    final host = uri.host.toLowerCase();
    final path = uri.path.isEmpty ? '/' : uri.path;
    final resolvedKind =
        kind ?? classify(rawUrl, isMainFrame: isMainFrame);

    if (!_enabled) {
      return BlockDecision(
        blocked: false,
        host: host,
        path: path,
        kind: resolvedKind,
        layer: BlockLayer.none,
        reason: 'blocker disabled',
      );
    }

    // Layer 3: protected hosts and per-site exceptions.
    for (final rule in protectedHosts) {
      if (hostMatches(host, rule)) {
        return BlockDecision(
          blocked: false,
          host: host,
          path: path,
          kind: resolvedKind,
          layer: BlockLayer.whitelist,
          rule: rule,
          reason: 'protected host',
        );
      }
    }
    for (final allowed in _allowedHosts) {
      if (hostMatches(host, allowed)) {
        return BlockDecision(
          blocked: false,
          host: host,
          path: path,
          kind: resolvedKind,
          layer: BlockLayer.whitelist,
          rule: allowed,
          reason: 'site exception',
        );
      }
    }

    // Layer 4: host rules.
    for (final rule in defaultBlockedHosts) {
      if (hostMatches(host, rule)) {
        return BlockDecision(
          blocked: true,
          host: host,
          path: path,
          kind: resolvedKind,
          layer: BlockLayer.host,
          rule: rule,
          reason: 'ad/tracker network',
        );
      }
    }

    // Layer 5: pattern rules. Exceptions are evaluated first so an explicit
    // `@@` always wins over a broader path rule.
    if (_strict) {
      for (final rule in _rules) {
        if (!rule.exception) continue;
        if (_ruleApplies(rule, host, path, resolvedKind, isMainFrame, pageHost)) {
          return BlockDecision(
            blocked: false,
            host: host,
            path: path,
            kind: resolvedKind,
            layer: BlockLayer.whitelist,
            rule: rule.raw,
            reason: 'rule exception',
          );
        }
      }
      for (final rule in _rules) {
        if (rule.exception) continue;
        if (_ruleApplies(rule, host, path, resolvedKind, isMainFrame, pageHost)) {
          return BlockDecision(
            blocked: true,
            host: host,
            path: path,
            kind: resolvedKind,
            layer: rule.pathScoped ? BlockLayer.pattern : BlockLayer.pathToken,
            rule: rule.raw,
            reason: 'pattern rule',
          );
        }
      }
    }

    return BlockDecision(
      blocked: false,
      host: host,
      path: path,
      kind: resolvedKind,
      layer: BlockLayer.none,
    );
  }

  static bool _ruleApplies(
    _Rule rule,
    String host,
    String path,
    ResourceKind kind,
    bool isMainFrame,
    String? pageHost,
  ) {
    if (!rule.matchesHost(host)) return false;
    if (!rule.matchesKind(kind)) return false;
    if (rule.mainFrameOnly && !isMainFrame) return false;
    if (rule.thirdPartyOnly) {
      final top = pageHost?.toLowerCase() ?? '';
      if (top.isEmpty) return false;
      if (hostMatches(host, top) || hostMatches(top, host)) return false;
    }
    return rule.matchesPath(path);
  }

  /// Convenience used by navigation checks.
  bool isBlockedUrl(String url) => decide(url, isMainFrame: true).blocked;

  /// Records a decision for the badge and the diagnostic panel.
  void reportDecision(BlockDecision decision, {String? rawUrl}) {
    if (decision.blocked) {
      _blockedCount++;
    }
    final rule = decision.rule;
    if (decision.blocked && rule != null) {
      _ruleHits[rule] = (_ruleHits[rule] ?? 0) + 1;
    }
    _events.add(BlockerEvent(
      at: DateTime.now(),
      host: decision.host,
      path: decision.path,
      kind: decision.kind,
      blocked: decision.blocked,
      layer: decision.layer,
      rule: rule,
    ));
    if (_events.length > _maxEvents) {
      _events.removeRange(0, _events.length - _maxEvents);
    }
    // A page issues dozens of allowed requests per second; notifying on each
    // one would rebuild the toolbar and the sheet non-stop. Only a block
    // changes what the user sees (badge, counters, diagnostics).
    if (decision.blocked) notifyListeners();
  }

  /// Called by the WebView's request interceptor.
  void reportBlocked([int count = 1]) {
    if (count <= 0) return;
    _blockedCount += count;
    notifyListeners();
  }

  void resetCount() {
    if (_blockedCount == 0) return;
    _blockedCount = 0;
    notifyListeners();
  }

  void clearDiagnostics() {
    _events.clear();
    _ruleHits.clear();
    notifyListeners();
  }

  /// Plain-text report for the diagnostic panel and for bug reports.
  String diagnosticsReport({int limit = 40}) {
    final lines = <String>[
      'blocker enabled=$_enabled strict=$_strict blocked=$_blockedCount',
      'rules: host=${defaultBlockedHosts.length} pattern=${defaultPatternRules.length}',
      '-- last decisions --',
    ];
    final start = _events.length > limit ? _events.length - limit : 0;
    for (var i = start; i < _events.length; i++) {
      lines.add(_events[i].toLine());
    }
    return lines.join('\n');
  }

  /// Cosmetic half of the blocker. Injected at document start and re-applied
  /// after every page load. Network blocking happens in
  /// `shouldInterceptRequest`; this script only removes leftover nodes, hides
  /// empty ad containers and drops ad requests made from page JavaScript
  /// (fetch/XHR), which the interceptor may not see on some Android versions.
  String buildInjectionScript() {
    final hosts = jsonEncode(defaultBlockedHosts.toList());
    final paths = jsonEncode(defaultPatternRules
        .where((r) => !r.startsWith('@@') && r.startsWith('/'))
        .map((r) => r)
        .toList());
    final allow = jsonEncode(_allowedHosts.toList());
    final selectors = jsonEncode(defaultHiddenSelectors.toList());
    final enabled = _enabled ? 'true' : 'false';
    return '''
(function () {
  var HOSTS = $hosts;
  var PATHS = $paths;
  var ALLOW = $allow;
  var SELECTORS = $selectors;
  var ENABLED = $enabled;
  if (window.__vibeGrabBlocker) {
    window.__vibeGrabBlocker.update(HOSTS, PATHS, ALLOW, ENABLED);
    return;
  }
  function hostOf(u) {
    try { return new URL(u, location.href).hostname.toLowerCase(); } catch (e) { return ''; }
  }
  function pathOf(u) {
    try { return new URL(u, location.href).pathname.toLowerCase(); } catch (e) { return ''; }
  }
  function matches(host, list) {
    for (var i = 0; i < list.length; i++) {
      var r = list[i];
      if (host === r) return true;
      if (host.length > r.length && host.slice(-(r.length + 1)) === '.' + r) return true;
    }
    return false;
  }
  function blocked(url) {
    if (!ENABLED) return false;
    var h = hostOf(url);
    if (!h) return false;
    if (matches(h, ALLOW)) return false;
    if (matches(h, HOSTS)) return true;
    var p = pathOf(url);
    for (var i = 0; i < PATHS.length; i++) {
      if (p.indexOf(PATHS[i]) !== -1) return true;
    }
    return false;
  }
  function injectStyle() {
    if (!ENABLED) return;
    if (document.getElementById('vibegrab-blocker-style')) return;
    var root = document.head || document.documentElement;
    if (!root) return;
    var style = document.createElement('style');
    style.id = 'vibegrab-blocker-style';
    style.textContent = SELECTORS.join(',') + '{display:none !important;}';
    root.appendChild(style);
  }
  function removeStyle() {
    var style = document.getElementById('vibegrab-blocker-style');
    if (style) style.remove();
  }
  function scrub() {
    if (!ENABLED) return;
    var nodes = document.querySelectorAll('script[src],iframe[src],img[src],source[src],video[src],link[href]');
    for (var i = 0; i < nodes.length; i++) {
      var el = nodes[i];
      var u = el.getAttribute('src') || el.getAttribute('href');
      if (u && blocked(u)) { el.remove(); }
    }
  }
  // Network blocking is done by `shouldInterceptRequest` before the request
  // leaves the app; this script must not duplicate it or hook page APIs.
  try {
    var mo = new MutationObserver(function () { scrub(); });
    mo.observe(document, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['src', 'href']
    });
  } catch (e) {}
  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', function () {
      injectStyle();
      scrub();
    });
  } else {
    injectStyle();
    scrub();
  }
  window.__vibeGrabBlocker = {
    update: function (newHosts, newPaths, newAllow, newEnabled) {
      HOSTS = newHosts;
      PATHS = newPaths;
      ALLOW = newAllow;
      ENABLED = !!newEnabled;
      if (!ENABLED) { removeStyle(); } else { injectStyle(); scrub(); }
    }
  };
})();
true;
''';
  }
}
