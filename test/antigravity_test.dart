import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:heanetwork/app.dart';
import 'package:heanetwork/core/config/config_builder.dart';
import 'package:heanetwork/core/models/settings.dart';
import 'package:heanetwork/core/parsers/import_parser.dart';
import 'package:heanetwork/core/services/antigravity_check.dart';
import 'package:heanetwork/core/services/antigravity_patcher.dart';
import 'package:heanetwork/core/services/core_controller.dart';
import 'package:heanetwork/platform/windows/elevation.dart';
import 'package:heanetwork/platform/windows/system_proxy.dart';
import 'package:heanetwork/ui/antigravity_page.dart';
import 'package:heanetwork/ui/shell.dart';

import 'fixtures.dart';
import 'support.dart';

Map<String, dynamic> antigravityConfig({
  bool enabled = true,
  CorePlatform platform = CorePlatform.windows,
  RoutingSettings? routing,
}) {
  final cache = Directory.systemTemp.createTempSync('hea_ag_config_');
  addTearDown(() => cache.deleteSync(recursive: true));
  return buildConfig(
    profile: parseLink(sampleLinks['vless-reality-vision']!),
    settings: AppSettings(
      antigravityEnabled: enabled,
      mode: ConnectionMode.tun,
      fakeIp: true,
    ),
    routing: routing ?? RoutingSettings(defaultAction: RouteAction.direct),
    env: BuildEnv(
      platform: platform,
      ruleSetDir: cache.path,
      cacheFile: '${cache.path}/cache.db',
      clashPort: 19191,
      clashSecret: 's',
      elevated: true,
      ruleSets: const {},
    ),
  );
}

List<Map<String, dynamic>> rulesOf(
  Map<String, dynamic> config,
  String section,
) => ((config[section] as Map)['rules'] as List).cast<Map<String, dynamic>>();

bool hasDomain(Map<String, dynamic> rule) =>
    (rule['domain'] as List?)?.contains(antigravityDomains.first) ?? false;

class _RealHttpOverrides extends HttpOverrides {}

Future<AntigravityCheckResult> check(
  Uri uri, {
  int? proxyPort,
  AntigravityProxy? httpProxy,
}) =>
    HttpOverrides.runWithHttpOverrides(
      () => checkAntigravity(uri, proxyPort: proxyPort, httpProxy: httpProxy),
      _RealHttpOverrides(),
    );

void main() {
  group('Antigravity routing', () {
    test('is off by default and the opt-in survives storage', () {
      final settings = AppSettings();
      expect(settings.antigravityEnabled, isFalse);
      expect(settings.toJson().containsKey('antigravityEnabled'), isFalse);
      settings.antigravityEnabled = true;
      expect(
        AppSettings.fromJson(settings.toJson()).antigravityEnabled,
        isTrue,
      );
    });

    test('adds process, domain and remote DNS rules only when enabled', () {
      final enabled = antigravityConfig();
      final routes = rulesOf(enabled, 'route');
      final domains = routes.singleWhere(hasDomain);
      expect(domains['domain'], dedicatedProxyDomains);
      expect(domains['domain'], contains('gemini.google.com'));
      expect(domains['outbound'], tagProxy);
      final process = routes.singleWhere(
        (r) =>
            (r['process_path_regex'] as List?)?.contains(
              antigravityProcessPattern,
            ) ??
            false,
      );
      expect(process['outbound'], tagProxy);
      expect(process['process_path_regex'], contains(geminiProcessPattern));
      expect((enabled['route'] as Map)['find_process'], isTrue);
      expect((enabled['route'] as Map)['final'], tagDirect);

      final dns = rulesOf(enabled, 'dns');
      final remote = dns.singleWhere(hasDomain);
      expect(remote['server'], tagDnsRemote);
      final fake = dns.indexWhere((r) => r['server'] == tagDnsFake);
      expect(
        dns.indexOf(remote),
        lessThan(fake),
        reason: 'FakeIP must not replace remote DNS',
      );

      final pattern = RegExp(
        antigravityProcessPattern.replaceFirst('(?i)', ''),
        caseSensitive: false,
      );
      for (final path in [
        r'C:\Users\u\AppData\Local\Programs\Antigravity\Antigravity.exe',
        r'C:\Tools\agy.exe',
        r'C:\Antigravity\resources\bin\language_server.exe',
        r'C:\Antigravity\language_server_windows_x64.exe',
      ]) {
        expect(pattern.hasMatch(path), isTrue, reason: path);
      }
      for (final other in [
        r'C:\Other\editor.exe',
        r'C:\Windsurf\resources\bin\language_server.exe',
      ]) {
        expect(pattern.hasMatch(other), isFalse, reason: other);
      }

      final geminiPattern = RegExp(
        geminiProcessPattern.replaceFirst('(?i)', ''),
        caseSensitive: false,
      );
      for (final path in [
        r'C:\Users\u\AppData\Local\Google\Gemini\Gemini.exe',
        r'C:\Users\u\AppData\Local\Google\Gemini\app-1.29.3\Gemini.exe',
        r'C:\Users\u\AppData\Local\Google\Gemini\app-1.29.3\GeminiAppLauncher.exe',
        r'C:\Users\u\AppData\Local\Google\Gemini\app-1.29.3\GeminiConnector.exe',
      ]) {
        expect(geminiPattern.hasMatch(path), isTrue, reason: path);
      }
      for (final other in [
        r'C:\Other\editor.exe',
        r'C:\Games\gemini-game.exe',
        r'C:\Tools\my-gemini.exe',
      ]) {
        expect(geminiPattern.hasMatch(other), isFalse, reason: other);
      }

      final disabled = antigravityConfig(enabled: false);
      expect(rulesOf(disabled, 'route').any(hasDomain), isFalse);
      expect((disabled['route'] as Map).containsKey('find_process'), isFalse);
    });

    test('does not add hidden Windows rules on Android', () {
      final config = antigravityConfig(platform: CorePlatform.android);
      expect(rulesOf(config, 'route').any(hasDomain), isFalse);
      expect(
        rulesOf(
          config,
          'route',
        ).any((r) => r.containsKey('process_path_regex')),
        isFalse,
      );
    });

    test('the user’s own direct and DNS rules keep priority', () {
      final config = antigravityConfig(
        routing: RoutingSettings(
          defaultAction: RouteAction.direct,
          domains: [
            DomainRule(
              kind: DomainRuleKind.domain,
              value: antigravityDomains.first,
              action: RouteAction.direct,
            ),
          ],
        ),
      );
      final routes = rulesOf(config, 'route').where(hasDomain).toList();
      expect(routes, hasLength(2));
      expect(routes.first['outbound'], tagDirect);
      expect(routes.last['outbound'], tagProxy);
      final dns = rulesOf(config, 'dns').where(hasDomain).toList();
      expect(dns.first['server'], tagDnsDirect);
      expect(dns.last['server'], tagDnsRemote);
    });

    test('the real core accepts the enabled configuration', () async {
      final core = File(
        Platform.environment['HEA_CORE'] ??
            '${Directory.current.path}\\.cache\\core\\sing-box.exe',
      );
      if (!core.existsSync()) {
        markTestSkipped('core not found');
        return;
      }
      final dir = Directory.systemTemp.createTempSync('hea_ag_core_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File('${dir.path}/config.json')
        ..writeAsStringSync(jsonEncode(antigravityConfig()));
      final result = await Process.run(core.path, [
        'check',
        '-c',
        file.path,
        '-D',
        dir.path,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }, testOn: 'windows');
  });

  group('Antigravity checks', () {
    test('reads HTTP and recognises the location refusal', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        if (request.uri.path == '/blocked') {
          request.response.statusCode = 400;
          request.response.write('{"error":"User location is not supported"}');
        } else {
          request.response.statusCode = 404;
        }
        request.response.close();
      });
      final base = 'http://127.0.0.1:${server.port}';
      final reachable = await check(Uri.parse('$base/ok'));
      expect(reachable.reachable, isTrue);
      expect(reachable.statusCode, 404);
      expect(reachable.regionBlocked, isFalse);

      final blocked = await check(Uri.parse('$base/blocked'));
      expect(blocked.statusCode, 400);
      expect(blocked.regionBlocked, isTrue);
    });

    test(
      'uses the supplied local proxy instead of the target network',
      () async {
        final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => proxy.close(force: true));
        var requestedHost = '';
        proxy.listen((request) {
          requestedHost = request.uri.host;
          request.response.statusCode = 200;
          request.response.close();
        });
        final result = await check(
          Uri.parse('http://antigravity.invalid/'),
          proxyPort: proxy.port,
        );
        expect(result.statusCode, 200);
        expect(requestedHost, 'antigravity.invalid');
      },
    );
  });

  group('Antigravity client patch', () {
    late Directory install;
    late File binary;
    late AntigravityPatcher patcher;
    late int stops;

    setUp(() {
      install = Directory.systemTemp.createTempSync('hea_ag_patch_');
      addTearDown(() => install.deleteSync(recursive: true));
      binary = File(
        '${install.path}${Platform.pathSeparator}resources${Platform.pathSeparator}bin${Platform.pathSeparator}language_server.exe',
      )..createSync(recursive: true);
      stops = 0;
      patcher = AntigravityPatcher(
        environment: const {},
        runningExecutables: () => const [],
        stopProcesses: () async => stops++,
      );
    });

    test('patches without changing size and restores the exact bytes', () async {
      final original = ascii.encode(
        'MZ-prefix-ineligible-and-ineligible_tiers-suffix',
      );
      binary.writeAsBytesSync(original);

      final before = await patcher.inspect(installRoots: [install.path]);
      expect(before.hasOriginal, isTrue);
      expect(before.files.single.occurrences, 2);

      final patched = await patcher.apply(installRoots: [install.path]);
      expect(patched.isPatched, isTrue);
      expect(patched.changedFiles, 1);
      expect(stops, 1);
      expect(binary.lengthSync(), original.length);
      expect(
        binary.readAsBytesSync(),
        ascii.encode('MZ-prefix-inexigible-and-inexigible_tiers-suffix'),
      );
      expect(binary.parent.listSync().whereType<File>(), hasLength(1));

      final again = await patcher.apply(installRoots: [install.path]);
      expect(again.changedFiles, 0);
      expect(stops, 1);

      final restored = await patcher.apply(
        restore: true,
        installRoots: [install.path],
      );
      expect(restored.hasOriginal, isTrue);
      expect(restored.changedFiles, 1);
      expect(stops, 2);
      expect(binary.readAsBytesSync(), original);
    });

    test('leaves an unknown build untouched', () async {
      final unknown = ascii.encode('MZ-a-new-build-without-the-field');
      binary.writeAsBytesSync(unknown);

      final report = await patcher.inspect(installRoots: [install.path]);
      expect(report.files.single.state, AntigravityBinaryState.unsupported);

      final result = await patcher.apply(installRoots: [install.path]);
      expect(result.changedFiles, 0);
      expect(stops, 0);
      expect(binary.readAsBytesSync(), unknown);
    });

    test('finds a running custom install and both bundled binaries', () async {
      binary.writeAsBytesSync(ascii.encode('ineligible'));
      final extension = File(
        '${install.path}${Platform.pathSeparator}resources${Platform.pathSeparator}app${Platform.pathSeparator}extensions${Platform.pathSeparator}antigravity${Platform.pathSeparator}bin${Platform.pathSeparator}language_server_windows_x64.exe',
      )..createSync(recursive: true);
      extension.writeAsBytesSync(ascii.encode('ineligible'));
      final custom = AntigravityPatcher(
        environment: const {},
        runningExecutables: () => [binary.path],
        stopProcesses: () async {},
      );

      final report = await custom.inspect(installRoots: [install.path]);
      expect(report.files, hasLength(2));
      expect(report.hasOriginal, isTrue);
    });

    test('streams across the 1 MiB chunk boundary without corrupting bytes', () async {
      // Place "ineligible" right across the 1 MiB boundary (offset 1048572..1048581).
      const boundary = 1024 * 1024;
      final marker = ascii.encode('ineligible');
      final data = List<int>.filled(boundary + 64, 0x41);
      final splitAt = boundary - 4;
      for (var i = 0; i < marker.length; i++) {
        data[splitAt + i] = marker[i];
      }
      binary.writeAsBytesSync(data);

      final before = await patcher.inspect(installRoots: [install.path]);
      expect(before.hasOriginal, isTrue);
      expect(before.files.single.occurrences, 1);

      final patched = await patcher.apply(installRoots: [install.path]);
      expect(patched.isPatched, isTrue);
      expect(patched.changedFiles, 1);
      expect(binary.lengthSync(), data.length);
      final afterBytes = binary.readAsBytesSync();
      expect(
        ascii.decode(afterBytes.sublist(splitAt, splitAt + marker.length)),
        'inexigible',
      );

      final restored = await patcher.apply(
        restore: true,
        installRoots: [install.path],
      );
      expect(restored.hasOriginal, isTrue);
      expect(binary.readAsBytesSync(), data);
    });
  });

  group('Antigravity interface', () {
    testWidgets('the opt-in shows the tab and opens its page', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = makeState();
      state.settings.locale = 'ru';
      await tester.pumpWidget(HeaApp(state: state, home: const Shell()));
      await tester.pump();
      expect(find.text('Antigravity'), findsNothing);

      state.updateSettings((s) => s.antigravityEnabled = true);
      await tester.pump();
      expect(find.text('Antigravity'), findsOneWidget);
      await tester.tap(find.text('Antigravity'));
      await tester.pump();
      expect(find.text('Доступ к Antigravity'), findsOneWidget);
      expect(find.text('VPN не подключён'), findsOneWidget);
      expect(find.text(antigravityDomains.first), findsOneWidget);
      expect(find.text('Проверить'), findsOneWidget);

      state.updateSettings((s) => s.antigravityEnabled = false);
      await tester.pump();
      expect(find.text('Antigravity'), findsNothing);
      expect(find.text('Главная'), findsWidgets);
    });

    testWidgets('the client patch button fixes the binary and updates status', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1000);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final install = Directory.systemTemp.createTempSync('hea_ag_patch_ui_');
      addTearDown(() => install.deleteSync(recursive: true));
      final binary = File(
        '${install.path}${Platform.pathSeparator}resources${Platform.pathSeparator}bin${Platform.pathSeparator}language_server.exe',
      )..createSync(recursive: true);
      binary.writeAsBytesSync(ascii.encode('MZ-ineligible'));
      var stops = 0;
      final patcher = AntigravityPatcher(
        environment: const {},
        runningExecutables: () => [binary.path],
        stopProcesses: () async => stops++,
      );
      final state = makeState()..settings.locale = 'ru';

      Future<void> pumpUntil(String text) async {
        for (var i = 0; i < 200; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.text(text).evaluate().isNotEmpty) return;
        }
      }

      await tester.pumpWidget(
        HeaApp(state: state, home: AntigravityPage(patcher: patcher)),
      );
      await pumpUntil('Требуется исправление клиента');
      expect(find.text('Требуется исправление клиента'), findsOneWidget);

      final fix = find.text('Исправить клиент');
      await tester.ensureVisible(fix);
      await tester.tap(fix);
      await tester.pumpAndSettle();
      expect(
        find.text(
          'Сохраните несохранённую работу. Antigravity и Language Server будут закрыты перед изменением файлов. После завершения запустите Antigravity снова.',
        ),
        findsOneWidget,
      );
      await tester.tap(fix.last);
      await pumpUntil('Клиентская проверка отключена');

      expect(stops, 1);
      expect(binary.readAsBytesSync(), ascii.encode('MZ-inexigible'));
      expect(find.text('Клиентская проверка отключена'), findsOneWidget);
      expect(find.text('Восстановить'), findsOneWidget);
    });

    testWidgets('the setting appears in Settings and persists', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = makeState();
      state.settings.locale = 'ru';
      await tester.pumpWidget(
        HeaApp(
          state: state,
          home: const Shell(initialTab: ShellTab.settings),
        ),
      );
      await tester.pump();
      final setting = find.widgetWithText(SwitchListTile, 'Antigravity');
      await tester.ensureVisible(setting);
      await tester.pump();
      expect(state.settings.antigravityEnabled, isFalse);
      await tester.runAsync(() async {
        await tester.tap(setting);
        await tester.pump();
        expect(state.settings.antigravityEnabled, isTrue);
        await state.store.flush();
      });
      final saved = jsonDecode(
        File('${state.paths.data.path}/settings.json').readAsStringSync(),
      );
      expect(saved['antigravityEnabled'], isTrue);
    });

    testWidgets(
      'dedicated HTTP proxy input is obscured by default and connects without VPN',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final core = FakeCore();
        final state = makeState(core: core, elevated: true);
        state.settings
          ..locale = 'ru'
          ..mode = ConnectionMode.tun
          ..antigravityEnabled = true;

        await tester.pumpWidget(
          HeaApp(
            state: state,
            home: const Shell(initialTab: ShellTab.antigravity),
          ),
        );
        await tester.pump();

        final fieldFinder = find.byType(TextField);
        expect(tester.widget<TextField>(fieldFinder).obscureText, isTrue);

        // Toggle visibility on and back off.
        await tester.tap(find.byIcon(Icons.visibility_outlined));
        await tester.pump();
        expect(tester.widget<TextField>(fieldFinder).obscureText, isFalse);
        await tester.tap(find.byIcon(Icons.visibility_off_outlined));
        await tester.pump();
        expect(tester.widget<TextField>(fieldFinder).obscureText, isTrue);

        const sample = 'u_9mhu5cgofh:qnpyoqw53h78yp36@111.11.123.11:2443';
        await tester.enterText(fieldFinder, sample);
        await tester.pump();
        final connectBtn = find.text('Подключить');
        await tester.ensureVisible(connectBtn);
        await tester.pump();
        await tester.tap(connectBtn);
        await tester.pump();
        for (var i = 0; i < 40 && !state.antigravityProxyRunning; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
        }
        await tester.runAsync(() => state.store.flush());
        await tester.pump();

        expect(state.antigravityProxyRunning, isTrue,
            reason: 'error=${state.antigravityError}, role=${state.coreRole}, core=${core.status}');
        expect(state.isConnected, isFalse);
        expect(state.activeAntigravityPort, isNotNull);
        expect(find.text('HTTP-прокси подключён'), findsOneWidget);
        expect(
          find.text(
            '111.11.123.11:2443 · 127.0.0.1:${state.activeAntigravityPort} · без VPN',
          ),
          findsOneWidget,
        );
        expect(find.text('Запустить Antigravity с прокси'), findsOneWidget);
        expect(find.text('Запустить Gemini с прокси'), findsOneWidget);
        // Credentials must never appear in any status tile.
        expect(
          find.descendant(
            of: find.byType(ListTile),
            matching: find.textContaining('qnpyoqw53h78yp36'),
          ),
          findsNothing,
        );

        final disconnectBtn = find.text('Отключить');
        await tester.ensureVisible(disconnectBtn);
        await tester.pump();
        await tester.tap(disconnectBtn);
        await tester.pump();
        for (var i = 0; i < 40 && core.status != CoreStatus.stopped; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await tester.pump();
        }
        await tester.runAsync(() => state.store.flush());
        await tester.pump();
        expect(state.antigravityProxyRunning, isFalse);
        expect(core.status, CoreStatus.stopped);
        expect(find.text('VPN не подключён'), findsOneWidget);
      },
    );
  });

  group('Antigravity dedicated HTTP proxy', () {
    const sample = 'u_9mhu5cgofh:qnpyoqw53h78yp36@111.11.123.11:2443';

    test('parses supported HTTP(S) proxy formats and rejects invalid input', () {
      final bare = AntigravityProxy.tryParse(sample)!;
      expect(bare.host, '111.11.123.11');
      expect(bare.port, 2443);
      expect(bare.username, 'u_9mhu5cgofh');
      expect(bare.password, 'qnpyoqw53h78yp36');
      expect(bare.tls, isFalse);
      expect(bare.endpoint, '111.11.123.11:2443');
      expect(bare.raw, sample);
      expect(bare.toOutbound(tag: tagAntigravityProxy), {
        'type': 'http',
        'tag': tagAntigravityProxy,
        'server': '111.11.123.11',
        'server_port': 2443,
        'username': 'u_9mhu5cgofh',
        'password': 'qnpyoqw53h78yp36',
      });

      final https = AntigravityProxy.tryParse(
        'https://user:p%40ss:word@proxy.example.com/',
      )!;
      expect(https.host, 'proxy.example.com');
      expect(https.port, 443);
      expect(https.username, 'user');
      expect(https.password, 'p@ss:word');
      expect(https.tls, isTrue);
      expect(https.endpoint, 'https://proxy.example.com:443');
      expect(https.toOutbound(tag: tagAntigravityProxy)['tls'], {
        'enabled': true,
        'server_name': 'proxy.example.com',
      });

      final noAuth = AntigravityProxy.tryParse('10.0.0.5:8080')!;
      expect(noAuth.username, isEmpty);
      expect(noAuth.password, isEmpty);
      expect(noAuth.endpoint, '10.0.0.5:8080');

      final ipv6 = AntigravityProxy.tryParse('u:p@[2001:db8::1]:3128')!;
      expect(ipv6.host, '2001:db8::1');
      expect(ipv6.port, 3128);
      expect(ipv6.endpoint, '[2001:db8::1]:3128');

      for (final bad in [
        '',
        '   ',
        '111.11.123.11',
        'socks5://u:p@111.11.123.11:1080',
        '111.11.123.11:0',
        '111.11.123.11:70000',
        '111.11.123.11:abc',
        'user:pass@:2443',
      ]) {
        expect(AntigravityProxy.tryParse(bad), isNull, reason: bad);
      }
    });

    test('settings persist antigravityProxy and antigravityProxyEnabled', () {
      final settings = AppSettings();
      expect(settings.toJson().containsKey('antigravityProxy'), isFalse);
      expect(settings.toJson().containsKey('antigravityProxyEnabled'), isFalse);
      settings
        ..antigravityEnabled = true
        ..antigravityProxy = sample
        ..antigravityProxyEnabled = true;
      final restored = AppSettings.fromJson(settings.toJson());
      expect(restored.antigravityProxy, sample);
      expect(restored.antigravityProxyEnabled, isTrue);
      expect(restored.hasActiveAntigravityProxy, isTrue);
    });

    test('standalone and hybrid configs are accepted by the real core', () async {
      final core = File(
        Platform.environment['HEA_CORE'] ??
            '${Directory.current.path}\\.cache\\core\\sing-box.exe',
      );
      if (!core.existsSync()) {
        markTestSkipped('core not found');
        return;
      }
      final dir = Directory.systemTemp.createTempSync('hea_ag_proxy_core_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final env = BuildEnv(
        platform: CorePlatform.windows,
        ruleSetDir: dir.path,
        cacheFile: '${dir.path}/cache.db',
        clashPort: 19192,
        clashSecret: 's',
        elevated: true,
        corePath: core.path,
        appPath: r'C:\Program Files\HeaNetwork\heanetwork.exe',
        ruleSets: const {},
      );
      final proxy = AntigravityProxy.tryParse(sample)!;
      final settings = AppSettings(
        antigravityEnabled: true,
        antigravityProxy: sample,
        antigravityProxyEnabled: true,
        mode: ConnectionMode.tun,
        fakeIp: true,
      );

      Future<void> checkWithCore(String name, Map<String, dynamic> cfg) async {
        final file = File('${dir.path}/$name.json')
          ..writeAsStringSync(jsonEncode(cfg));
        final result = await Process.run(core.path, [
          'check',
          '-c',
          file.path,
          '-D',
          dir.path,
        ]);
        expect(result.exitCode, 0, reason: '$name: ${result.stderr}');
      }

      // 1. Standalone Antigravity loopback proxy config (main VPN off, NO TUN).
      final standalone = buildAntigravityProxyConfig(
        proxy: proxy,
        settings: settings,
        env: env,
      );
      final standaloneInbounds = (standalone['inbounds'] as List)
          .cast<Map<String, dynamic>>();
      expect(standaloneInbounds.any((i) => i['type'] == 'tun'), isFalse);
      expect(
        standaloneInbounds.single,
        {
          'type': 'mixed',
          'tag': tagAntigravityIn,
          'listen': '127.0.0.1',
          'listen_port': antigravityLocalPort,
        },
      );
      expect((standalone['route'] as Map)['final'], tagAntigravityProxy);
      expect((standalone['dns'] as Map)['final'], tagDnsAntigravity);
      final standaloneRules = rulesOf(standalone, 'route');
      expect(
        standaloneRules.any(
          (r) => r['ip_is_private'] == true && r['outbound'] == tagDirect,
        ),
        isTrue,
      );
      expect(
        standaloneRules.any(
          (r) => r['network'] == 'udp' && r['action'] == 'reject',
        ),
        isTrue,
      );
      await checkWithCore('standalone', standalone);

      // 2. Hybrid TUN VPN + dedicated Antigravity HTTP proxy.
      final hybridTun = buildConfig(
        profile: parseLink(sampleLinks['vless-reality-vision']!),
        settings: settings,
        routing: RoutingSettings(),
        env: env,
      );
      final tunInbounds = (hybridTun['inbounds'] as List)
          .cast<Map<String, dynamic>>();
      expect(tunInbounds.any((i) => i['tag'] == tagAntigravityIn), isTrue);
      expect(tunInbounds.any((i) => i['type'] == 'tun'), isTrue);
      final outTags = (hybridTun['outbounds'] as List)
          .cast<Map<String, dynamic>>()
          .map((o) => o['tag'])
          .toList();
      expect(outTags, containsAll([tagProxy, tagAntigravityProxy, tagDirect]));
      expect(
        rulesOf(hybridTun, 'route').singleWhere(
          (r) => hasDomain(r) && r['action'] == 'route',
        )['outbound'],
        tagAntigravityProxy,
      );
      expect(
        rulesOf(hybridTun, 'route').any(
          (r) =>
              r['inbound'] == tagAntigravityIn &&
              r['outbound'] == tagAntigravityProxy,
        ),
        isTrue,
      );
      await checkWithCore('hybrid_tun', hybridTun);

      // 3. Hybrid System Proxy VPN + Antigravity loopback proxy (NO TUN at all).
      final sysSettings = AppSettings.fromJson(settings.toJson())
        ..mode = ConnectionMode.systemProxy;
      final hybridSys = buildConfig(
        profile: parseLink(sampleLinks['vless-reality-vision']!),
        settings: sysSettings,
        routing: RoutingSettings(),
        env: env,
      );
      final inbounds = (hybridSys['inbounds'] as List).cast<Map<String, dynamic>>();
      expect(inbounds.any((i) => i['tag'] == 'mixed-in'), isTrue);
      expect(inbounds.any((i) => i['tag'] == tagAntigravityIn), isTrue);
      expect(inbounds.any((i) => i['type'] == 'tun'), isFalse);
      await checkWithCore('hybrid_sys', hybridSys);
    }, testOn: 'windows');

    test('authenticates HTTP proxy and detects 407 auth failure', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final expectedAuth = 'Basic ${base64Encode(utf8.encode('u1:p1'))}';
      server.listen((request) {
        final auth = request.headers.value(HttpHeaders.proxyAuthorizationHeader);
        if (auth != expectedAuth) {
          request.response
            ..statusCode = HttpStatus.proxyAuthenticationRequired
            ..headers.set(
              HttpHeaders.proxyAuthenticateHeader,
              'Basic realm="Proxy"',
            );
          request.response.close();
          return;
        }
        request.response
          ..statusCode = 200
          ..close();
      });

      final good = await check(
        Uri.parse('http://antigravity.invalid/'),
        httpProxy: AntigravityProxy(
          host: '127.0.0.1',
          port: server.port,
          username: 'u1',
          password: 'p1',
        ),
      );
      expect(good.reachable, isTrue);
      expect(good.statusCode, 200);
      expect(good.proxyAuthFailed, isFalse);

      final bad = await check(
        Uri.parse('http://antigravity.invalid/'),
        httpProxy: AntigravityProxy(
          host: '127.0.0.1',
          port: server.port,
          username: 'u1',
          password: 'wrong',
        ),
      );
      expect(bad.reachable, isFalse);
      expect(bad.proxyAuthFailed, isTrue);
    });

    test('completes promptly when proxy keeps TCP socket open after body', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close());
      server.listen((client) async {
        await client.first;
        const body = '{"error":"User location is not supported"}';
        client.write(
          'HTTP/1.1 400 Bad Request\r\n'
          'Content-Length: ${body.length}\r\n'
          'Connection: keep-alive\r\n\r\n'
          '$body',
        );
        await client.flush();
        // Deliberately keep the socket open; the check must not wait for EOF.
        await Future<void>.delayed(const Duration(seconds: 5));
        client.destroy();
      });

      final res = await checkAntigravity(
        Uri.parse('http://antigravity.invalid/'),
        httpProxy: AntigravityProxy(host: '127.0.0.1', port: server.port),
        timeout: const Duration(seconds: 3),
      );
      expect(res.statusCode, 400);
      expect(res.regionBlocked, isTrue);
      expect(res.elapsed, lessThan(const Duration(seconds: 1)));
    });

    test('detects Google GeoIP country code and flags unsupported regions', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) {
        final code = request.uri.path == '/ru' ? 'RU' : 'AT';
        request.response
          ..statusCode = 200
          ..write('<html><script>var ytcfg={"GL":"$code","HL":"en"};</script></html>')
          ..close();
      });

      final supported = await checkGoogleGeo(
        uri: Uri.parse('http://youtube.invalid/at'),
        httpProxy: AntigravityProxy(host: '127.0.0.1', port: server.port),
      );
      expect(supported.countryCode, 'AT');
      expect(supported.unsupported, isFalse);
      expect(supported.error, isNull);

      final blocked = await checkGoogleGeo(
        uri: Uri.parse('http://youtube.invalid/ru'),
        httpProxy: AntigravityProxy(host: '127.0.0.1', port: server.port),
      );
      expect(blocked.countryCode, 'RU');
      expect(blocked.unsupported, isTrue);
      expect(blocked.error, isNull);
    });

    test('auto-starts on init without VPN or elevation and stays independent of VPN toggle', () async {
      final core = FakeCore();
      final state = makeState(core: core, elevated: false);
      state.settings
        ..mode = ConnectionMode.systemProxy
        ..antigravityEnabled = true
        ..antigravityProxy = sample
        ..antigravityProxyEnabled = true;

      // Launch: standalone Antigravity starts immediately without admin or TUN.
      await state.init();
      expect(state.antigravityProxyRunning, isTrue);
      expect(state.antigravityStandaloneRunning, isTrue);
      expect(state.activeAntigravityPort, isNotNull);
      expect(state.isConnected, isFalse);
      expect(state.status, CoreStatus.stopped);
      expect(
        (core.lastConfig!['inbounds'] as List)
            .cast<Map<String, dynamic>>()
            .any((i) => i['type'] == 'tun'),
        isFalse,
      );
      expect((core.lastConfig!['route'] as Map)['final'], tagAntigravityProxy);

      // Connect main VPN: upgrades cleanly to hybrid config carrying both outbounds.
      await state.connect();
      expect(state.isConnected, isTrue);
      expect(state.status, CoreStatus.running);
      expect(state.antigravityProxyRunning, isTrue);
      expect(state.antigravityStandaloneRunning, isFalse);
      expect(state.activeAntigravityPort, isNotNull);
      final outTags = (core.lastConfig!['outbounds'] as List)
          .cast<Map<String, dynamic>>()
          .map((o) => o['tag'])
          .toList();
      expect(outTags, containsAll([tagProxy, tagAntigravityProxy]));

      // Disconnect main VPN: automatically returns to standalone Antigravity.
      await state.disconnect();
      expect(state.isConnected, isFalse);
      expect(state.status, CoreStatus.stopped);
      expect(state.antigravityProxyRunning, isTrue);
      expect(state.antigravityStandaloneRunning, isTrue);
      expect((core.lastConfig!['route'] as Map)['final'], tagAntigravityProxy);

      // App exit (keepAntigravity: false): tears down core completely.
      await state.disconnect(keepAntigravity: false);
      expect(state.antigravityProxyRunning, isFalse);
      expect(state.activeAntigravityPort, isNull);
      expect(core.status, CoreStatus.stopped);
    });

    test('elevation policy does not request admin rights for Antigravity proxy alone', () {
      final settings = AppSettings(
        mode: ConnectionMode.systemProxy,
        antigravityEnabled: true,
        antigravityProxy: sample,
        antigravityProxyEnabled: true,
      );
      expect(
        shouldElevateOnLaunch(
          settings: settings,
          elevated: false,
          args: const [],
        ),
        isFalse,
      );
      expect(
        shouldElevateOnLaunch(
          settings: settings,
          elevated: false,
          args: const [Autostart.flag],
        ),
        isFalse,
      );
    });

    test('applyAntigravityProxy works without elevation', () async {
      final core = FakeCore();
      final state = makeState(core: core, elevated: false);
      state.settings.antigravityEnabled = true;
      await state.applyAntigravityProxy(sample, enabled: true);
      expect(state.settings.antigravityProxy, sample);
      expect(state.settings.antigravityProxyEnabled, isTrue);
      expect(state.antigravityProxyRunning, isTrue);
      expect(state.activeAntigravityPort, isNotNull);
    });

    test('launchWithProxy passes Chromium flags and process-only proxy env', () async {
      final install = Directory.systemTemp.createTempSync('hea_ag_launch_');
      addTearDown(() => install.deleteSync(recursive: true));
      final exe = File(
        '${install.path}${Platform.pathSeparator}Antigravity.exe',
      )..writeAsBytesSync(const [0]);
      var stops = 0;
      String? startedExe;
      List<String>? startedArgs;
      Map<String, String>? startedEnv;
      final launcher = AntigravityPatcher(
        environment: const {'PATH': 'C:\\Windows'},
        runningExecutables: () => [exe.path],
        stopProcesses: () async => stops++,
        startProcess: (path, args, env) async {
          startedExe = path;
          startedArgs = args;
          startedEnv = env;
          return true;
        },
      );

      final ok = await launcher.launchWithProxy(
        2081,
        installRoots: [install.path],
      );
      expect(ok, isTrue);
      expect(stops, 1);
      expect(startedExe, exe.path);
      expect(
        startedArgs,
        contains('--proxy-server=http://127.0.0.1:2081'),
      );
      expect(startedEnv!['HTTP_PROXY'], 'http://127.0.0.1:2081');
      expect(startedEnv!['HTTPS_PROXY'], 'http://127.0.0.1:2081');
      expect(startedEnv!['NO_PROXY'], contains('127.0.0.1'));
    });

    test('launchGeminiWithProxy stops running Gemini, avoids blocked CLI flags, and passes proxy env', () async {
      final install = Directory.systemTemp.createTempSync('hea_gemini_launch_');
      addTearDown(() => install.deleteSync(recursive: true));
      final rootStub = File(
        '${install.path}${Platform.pathSeparator}Gemini.exe',
      )..writeAsBytesSync(const [0]);
      final appExe = File(
        '${install.path}${Platform.pathSeparator}app-1.29.3${Platform.pathSeparator}Gemini.exe',
      )..createSync(recursive: true);
      var stops = 0;
      String? startedExe;
      List<String>? startedArgs;
      Map<String, String>? startedEnv;
      final launcher = AntigravityPatcher(
        environment: const {'PATH': 'C:\\Windows'},
        runningExecutables: () => [appExe.path],
        stopGeminiProcesses: () async => stops++,
        startProcess: (path, args, env) async {
          startedExe = path;
          startedArgs = args;
          startedEnv = env;
          return true;
        },
      );

      final ok = await launcher.launchGeminiWithProxy(2081);
      expect(ok, isTrue);
      expect(stops, 1);
      expect(startedExe, rootStub.path);
      expect(startedArgs, isEmpty);
      expect(startedEnv!['HTTP_PROXY'], 'http://127.0.0.1:2081');
      expect(startedEnv!['HTTPS_PROXY'], 'http://127.0.0.1:2081');
      expect(startedEnv!['ALL_PROXY'], 'http://127.0.0.1:2081');
      expect(startedEnv!['grpc_proxy'], 'http://127.0.0.1:2081');
      expect(startedEnv!['NO_PROXY'], contains('127.0.0.1'));
      expect(
        startedEnv!['WEBVIEW2_ADDITIONAL_BROWSER_ARGUMENTS'],
        contains('--proxy-server=http://127.0.0.1:2081'),
      );
    });
  });
}
