import 'package:flutter_test/flutter_test.dart';
import 'package:vibegrab/services/browser_blocker_service.dart';

void main() {
  late BrowserBlockerService blocker;

  setUp(() async {
    blocker = BrowserBlockerService.instance;
    await blocker.setEnabled(true);
    await blocker.setStrict(true);
    for (final host in blocker.allowedHosts.toList()) {
      await blocker.disallowHost(host);
    }
    blocker.clearDiagnostics();
    blocker.resetCount();
  });

  group('layer 1 · normalization', () {
    test('rejects non-http schemes and empty hosts', () {
      expect(BrowserBlockerService.normalize('intent://x'), isNull);
      expect(BrowserBlockerService.normalize('file:///etc/passwd'), isNull);
      expect(BrowserBlockerService.normalize('https://'), isNull);
      expect(BrowserBlockerService.normalize('  '), isNull);
    });

    test('keeps the host lowercased', () {
      final uri = BrowserBlockerService.normalize('HTTPS://Ads.DoubleClick.NET/x');
      expect(uri!.host, 'ads.doubleclick.net');
    });
  });

  group('layer 2 · classification', () {
    test('infers the kind from the extension', () {
      expect(BrowserBlockerService.classify('https://a.com/x.js'),
          ResourceKind.script);
      expect(BrowserBlockerService.classify('https://a.com/x.css'),
          ResourceKind.stylesheet);
      expect(BrowserBlockerService.classify('https://a.com/x.png'),
          ResourceKind.image);
      expect(BrowserBlockerService.classify('https://a.com/x.mp4'),
          ResourceKind.media);
      expect(BrowserBlockerService.classify('https://a.com/x.woff2'),
          ResourceKind.font);
    });

    test('a main-frame request is a document', () {
      expect(BrowserBlockerService.classify('https://a.com/x.js',
          isMainFrame: true), ResourceKind.document);
    });

    test('Sec-Fetch-Dest wins over the extension', () {
      final kind = BrowserBlockerService.kindFromHeaders(
        {'Sec-Fetch-Dest': 'image', 'Accept': 'text/html'},
        isMainFrame: false,
      );
      expect(kind, ResourceKind.image);
    });

    test('falls back to Accept when Sec-Fetch-Dest is missing', () {
      expect(
        BrowserBlockerService.kindFromHeaders(
            {'accept': 'text/css,*/*;q=0.1'}, isMainFrame: false),
        ResourceKind.stylesheet,
      );
    });
  });

  group('layer 4 · host rules', () {
    test('blocks an advertising network and its sub-domains', () {
      final decision = blocker.decide('https://ads.doubleclick.net/pixel');
      expect(decision.blocked, isTrue);
      expect(decision.layer, BlockLayer.host);
      expect(decision.rule, 'doubleclick.net');
    });

    test('does not block an unrelated host', () {
      final decision = blocker.decide('https://example.com/article');
      expect(decision.blocked, isFalse);
    });

    test('host matching is not a substring match', () {
      expect(BrowserBlockerService.hostMatches('notdoubleclick.net',
          'doubleclick.net'), isFalse);
      expect(BrowserBlockerService.hostMatches('a.doubleclick.net',
          'doubleclick.net'), isTrue);
    });
  });

  group('layer 3 · whitelist', () {
    test('protected hosts are never blocked', () {
      for (final url in [
        'https://accounts.google.com/signin',
        'https://www.gstatic.com/recaptcha/api.js',
        'https://rr1---sn-x.googlevideo.com/videoplayback',
        'https://i.ytimg.com/vi/x/hq.jpg',
      ]) {
        final decision = blocker.decide(url);
        expect(decision.blocked, isFalse, reason: url);
        expect(decision.layer, BlockLayer.whitelist, reason: url);
      }
    });

    test('a per-site exception allows a blocked host', () async {
      await blocker.allowHost('doubleclick.net');
      final decision = blocker.decide('https://ads.doubleclick.net/pixel');
      expect(decision.blocked, isFalse);
      expect(decision.layer, BlockLayer.whitelist);
    });
  });

  group('layer 5 · pattern rules', () {
    test('blocks an ad path served by the page itself', () {
      final decision =
          blocker.decide('https://news.example.com/pagead/js/adsbygoogle.js');
      expect(decision.blocked, isTrue);
      expect(decision.layer, BlockLayer.pattern);
      expect(decision.rule, '/pagead/');
    });

    test('does not match the same word without the path separators', () {
      final decision =
          blocker.decide('https://news.example.com/homepageadvertising.html');
      expect(decision.blocked, isFalse);
    });

    test('strict mode off keeps host rules but drops path rules', () async {
      await blocker.setStrict(false);
      expect(
        blocker.decide('https://news.example.com/pagead/js/adsbygoogle.js').blocked,
        isFalse,
      );
      expect(
        blocker.decide('https://ads.doubleclick.net/pixel').blocked,
        isTrue,
      );
    });

    test('an explicit @@ exception wins over a path rule', () {
      final decision =
          blocker.decide('https://google.com/recaptcha/api.js');
      expect(decision.blocked, isFalse);
      expect(decision.layer, BlockLayer.whitelist);
      expect(decision.rule, contains('recaptcha'));
    });

    test('prebid endpoints are blocked', () {
      expect(
        blocker.decide('https://site.com/prebid/loader.js').blocked,
        isTrue,
      );
    });
  });

  group('layer 6 · diagnostics', () {
    test('records every decision with host, kind, layer and rule', () {
      blocker.reportDecision(
        blocker.decide('https://ads.doubleclick.net/pixel'),
      );
      final event = blocker.recentEvents.last;
      expect(event.host, 'ads.doubleclick.net');
      expect(event.blocked, isTrue);
      expect(event.layer, BlockLayer.host);
      expect(event.rule, 'doubleclick.net');
      expect(event.toLine(), contains('BLOCK'));
    });

    test('the ring buffer is bounded', () {
      for (var i = 0; i < 260; i++) {
        blocker.reportDecision(blocker.decide('https://example.com/$i'));
      }
      expect(blocker.recentEvents.length, 200);
    });

    test('counts and per-rule hits are kept', () {
      final decision = blocker.decide('https://ads.doubleclick.net/pixel');
      blocker.reportDecision(decision);
      blocker.reportDecision(decision);
      expect(blocker.blockedCount, 2);
      expect(blocker.ruleHits['doubleclick.net'], 2);
      blocker.resetCount();
      expect(blocker.blockedCount, 0);
    });

    test('the text report includes the decision line', () {
      blocker.reportDecision(
        blocker.decide('https://ads.doubleclick.net/pixel'),
      );
      final report = blocker.diagnosticsReport();
      expect(report, contains('host=ads.doubleclick.net'));
      expect(report, contains('rule=doubleclick.net'));
    });
  });

  test('a disabled blocker allows everything', () async {
    await blocker.setEnabled(false);
    expect(blocker.decide('https://ads.doubleclick.net/pixel').blocked, isFalse);
    await blocker.setEnabled(true);
  });
}
