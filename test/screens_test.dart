// Pumps every screen on desktop, phone and TV sized surfaces in both
// languages and themes. Any overflow or build error fails the test.
//
// With HEA_SCREENSHOTS=1 the rendered screens are also written to
// docs/screenshots, which is how the images in the README are produced:
//   $env:HEA_SCREENSHOTS=1; flutter test test/screens_test.dart
import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:heanetwork/app.dart';
import 'package:heanetwork/core/config/config_builder.dart';
import 'package:heanetwork/core/models/panel_routing.dart';
import 'package:heanetwork/core/models/profile.dart';
import 'package:heanetwork/core/models/settings.dart';
import 'package:heanetwork/core/services/app_catalog.dart';
import 'package:heanetwork/core/services/clash_api.dart';
import 'package:heanetwork/core/services/core_controller.dart';
import 'package:heanetwork/core/services/updater.dart';
import 'package:heanetwork/platform/windows/desktop_shell.dart';
import 'package:heanetwork/state/app_state.dart';
import 'package:heanetwork/ui/config_list.dart' show importText;
import 'package:heanetwork/ui/home_page.dart';
import 'package:heanetwork/ui/settings_page.dart';
import 'package:heanetwork/ui/shell.dart';

import 'support.dart';

final saveShots = Platform.environment['HEA_SCREENSHOTS'] == '1';

const desktop = Size(1000, 668);
const phone = Size(400, 860);

/// Android TV at 1080p reports 960 x 540 logical pixels.
const tv = Size(960, 540);
const compact = Size(324, 250);

Future<void> shoot(WidgetTester tester, String name) async {
  if (!saveShots) return;
  // App icons are decoded off the test's fake clock.
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 400)));
  await tester.pump();
  final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('shot')));
  final bytes = await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1.5);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data!.buffer.asUint8List();
  });
  final file = File('docs/screenshots/$name.png');
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes!);
}

Future<void> pumpApp(
  WidgetTester tester,
  AppState state, {
  required Size size,
  int tab = ShellTab.home,
  Widget? home,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  // Icons come from a real decoder, so resolve them before the fake clock
  // takes over; the widgets then find them already cached.
  await tester.runAsync(() => Future.wait([
        for (final a in state.routing.apps)
          AppCatalog.icon(processPath: a.processPath, packageName: a.packageName),
      ]));
  await tester.pumpWidget(RepaintBoundary(
    key: const ValueKey('shot'),
    child: HeaApp(state: state, home: home ?? Shell(initialTab: tab)),
  ));
  // The logo is an image asset, decoded asynchronously like the icons.
  await tester.runAsync(() => precacheImage(
      const AssetImage('assets/icons/app.png'), tester.element(find.byType(HeaApp))));
  await tester.pump(const Duration(milliseconds: 600));
}

void connectedSample(AppState state) {
  state
    ..connectedSince = DateTime.now().subtract(const Duration(minutes: 83, seconds: 12))
    ..speed = const TrafficSample(182 * 1024, 4 * 1024 * 1024 + 300000)
    ..totalUp = 96 * 1024 * 1024
    ..totalDown = 1560 * 1024 * 1024
    ..updateSettings((_) {}, affectsCore: false);
}

void main() {
  setUpAll(loadTestFonts);

  for (final (label, size) in [('desktop', desktop), ('phone', phone), ('tv', tv)]) {
    final platform = label == 'desktop' ? CorePlatform.windows : CorePlatform.android;
    final isTv = label == 'tv';
    // Desktop screens use Windows typography, the others Android's.
    final variant = TargetPlatformVariant.only(
        label == 'desktop' ? TargetPlatform.windows : TargetPlatform.android);

    group(label, () {
      testWidgets('home lists the configurations, disconnected', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark';
        await pumpApp(tester, state, size: size);
        expect(find.text('Отключено'), findsOneWidget);
        // The selected server shows in the panel and in the list.
        expect(find.text('Нидерланды · Reality'), findsNWidgets(2));
        expect(find.text('Домашний AmneziaWG'), findsOneWidget);
        expect(find.text('Hea Premium'), findsOneWidget);
        // The mode switch exists only where there is a choice of mode.
        expect(find.byIcon(Icons.shield_rounded),
            platform == CorePlatform.windows ? findsOneWidget : findsNothing);
        await shoot(tester, '${label}_home_off');
      }, variant: variant);

      testWidgets('home, connected, light theme', (tester) async {
        final state = makeState(platform: platform, elevated: true, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'light'
          ..mode = ConnectionMode.tun;
        await pumpApp(tester, state, size: size);
        // Connecting probes for free ports, which is real I/O that the
        // widget tester's fake clock would never complete.
        await tester.runAsync(state.connect);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('Подключено'), findsOneWidget);
        expect((state.core as FakeCore).lastConfig, isNotNull);
        connectedSample(state);
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.text('4.29 MB/s'), findsOneWidget);
        await shoot(tester, '${label}_home_on_light');
        await state.disconnect();
        await tester.pump(const Duration(milliseconds: 100));
      }, variant: variant);

      testWidgets('home, connected, dark theme', (tester) async {
        final state = makeState(platform: platform, elevated: true, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark'
          ..mode = ConnectionMode.tun;
        await pumpApp(tester, state, size: size);
        await tester.runAsync(state.connect);
        connectedSample(state);
        // One frame to start the transitions, one to finish them.
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 1500));
        expect(find.text('Подключено'), findsOneWidget);
        await shoot(tester, '${label}_home_on');
        await state.disconnect();
        await tester.pump(const Duration(milliseconds: 100));
      }, variant: variant);

      testWidgets('home, english, empty and error states', (tester) async {
        final state = makeState(platform: platform, populated: false, tv: isTv);
        state.settings.locale = 'en';
        await pumpApp(tester, state, size: size);
        expect(find.text('Disconnected'), findsOneWidget);
        expect(find.text('No servers yet'), findsOneWidget);
        // A TV is offered the phone route first; everything else the clipboard.
        expect(find.text('Receive from a phone (QR)'), isTv ? findsOneWidget : findsNothing);
        expect(find.text('Paste from clipboard'), isTv ? findsNothing : findsOneWidget);
        await tester.tap(find.byIcon(Icons.power_settings_new_rounded));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('No server selected'), findsOneWidget);
      }, variant: variant);

      testWidgets('a connection being set up can be called off', (tester) async {
        final core = SlowCore();
        final state = makeState(platform: platform, tv: isTv, core: core);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark';
        await pumpApp(tester, state, size: size);
        // Finding free ports is real I/O, so the start runs off the fake clock.
        late Future<void> connecting;
        await tester.runAsync(() async {
          connecting = state.connect();
          await Future<void>.delayed(const Duration(milliseconds: 150));
        });
        // One frame to start the title's cross-fade, one to finish it.
        await tester.pump(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 600));
        expect(state.status, CoreStatus.starting);
        expect(find.text('Подключение…'), findsOneWidget);
        expect(find.text('Отключено'), findsNothing);
        expect(find.text('Отменить подключение'), findsOneWidget);
        // The big button turns into "cancel" as well.
        expect(find.byIcon(Icons.close_rounded), findsOneWidget);
        expect(find.byIcon(Icons.power_settings_new_rounded), findsNothing);
        await shoot(tester, '${label}_home_connecting');

        await tester.tap(find.text('Отменить подключение'));
        await tester.runAsync(() => connecting);
        await tester.pump(const Duration(milliseconds: 300));
        expect(state.status, CoreStatus.stopped);
        expect(find.text('Отключено'), findsOneWidget);
        expect(find.byIcon(Icons.power_settings_new_rounded), findsOneWidget);
        expect(state.error, isNull);
        expect(find.text('Не удалось подключиться'), findsNothing);
      }, variant: variant);

      testWidgets('groups fold down to their header and back', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark';
        await pumpApp(tester, state, size: size);
        final sub = state.subscriptions.single;
        expect(find.text('Германия · XHTTP'), findsOneWidget);
        // Each group says how many servers it holds.
        expect(find.text('5'), findsOneWidget);
        expect(find.text('2'), findsOneWidget);

        Future<void> tapHeader(String title) async {
          await tester.ensureVisible(find.text(title));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.text(title));
          await tester.pump(const Duration(milliseconds: 300));
        }

        await tapHeader('Hea Premium');
        expect(sub.collapsed, isTrue);
        expect(find.text('Германия · XHTTP'), findsNothing);
        expect(find.text('США · Trojan'), findsNothing);
        // The selected server sits in the folded group, so the header keeps
        // naming it (next to the connection panel, which always does).
        expect(find.text('Нидерланды · Reality'), findsNWidgets(2));
        expect(find.text('Домашний AmneziaWG'), findsOneWidget,
            reason: 'the other group is untouched');
        await shoot(tester, '${label}_home_folded');

        await tapHeader('Мои серверы');
        expect(state.settings.ownServersCollapsed, isTrue);
        expect(find.text('Домашний AmneziaWG'), findsNothing);
        expect(find.text('Hea Premium'), findsOneWidget);
        expect(tester.takeException(), isNull);

        await tapHeader('Hea Premium');
        expect(sub.collapsed, isFalse);
        expect(find.text('Германия · XHTTP'), findsOneWidget);
      }, variant: variant);

      testWidgets('a folded group still answers its own buttons', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings.locale = 'ru';
        state.subscriptions.single.collapsed = true;
        await pumpApp(tester, state, size: size);
        expect(find.text('Германия · XHTTP'), findsNothing);

        // The menu button inside the header opens the menu, not the group.
        await tester.ensureVisible(find.text('Hea Premium'));
        await tester.pump(const Duration(milliseconds: 300));
        final header = find.ancestor(
            of: find.text('Hea Premium'), matching: find.byType(InkWell));
        await tester.tap(find.descendant(
            of: header.first, matching: find.byIcon(Icons.more_vert)));
        await tester.pumpAndSettle();
        expect(find.text('Переименовать'), findsOneWidget);
        expect(state.subscriptions.single.collapsed, isTrue);
      }, variant: variant);

      testWidgets('add menu', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark';
        await pumpApp(tester, state, size: size);
        await tester.tap(find.byIcon(Icons.add_rounded));
        await tester.pumpAndSettle();
        expect(find.text('Вставить из буфера'), findsOneWidget);
        expect(find.text('Получить с телефона (QR)'), findsOneWidget);
        await shoot(tester, '${label}_add');
      }, variant: variant);

      testWidgets('theme toggle switches between light and dark', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings.themeMode = 'dark';
        await pumpApp(tester, state, size: size);
        await tester.tap(find.byIcon(Icons.light_mode_outlined));
        await tester.pumpAndSettle();
        expect(state.settings.themeMode, 'light');
        expect(find.byIcon(Icons.dark_mode_outlined), findsOneWidget);
      }, variant: variant);

      testWidgets('routing', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark'
          ..mode = ConnectionMode.tun;
        await pumpApp(tester, state, size: size, tab: ShellTab.routing);
        expect(find.text('Всё через VPN'), findsOneWidget);
        await shoot(tester, '${label}_routing');

        // Changing a rule's action is persisted in the model.
        final rule = state.routing.apps.first;
        expect(rule.action, RouteAction.direct);
        await tester.ensureVisible(find.text('Блок').first);
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Блок').first);
        await tester.pump(const Duration(milliseconds: 300));
        expect(rule.action, RouteAction.block);
      }, variant: variant);

      testWidgets('settings', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings
          ..locale = 'ru'
          ..themeMode = 'dark';
        await pumpApp(tester, state, size: size, tab: ShellTab.settings);
        // The censorship-resistance block is gone from the page; the
        // protection itself stays on its automatic preset.
        expect(find.textContaining('Защита от блокировок'), findsNothing);
        expect(state.settings.antiDpi.preset, AntiDpiPreset.balanced);
        expect(find.text('Подключение'), findsOneWidget);
        await shoot(tester, '${label}_settings');

        // The device id that goes to the panel is shown to the user.
        await tester.dragUntilVisible(find.text('Отправлять HWID в панель'),
            find.byType(Scrollable).last, const Offset(0, -250));
        expect(find.textContaining(state.device!.hwid), findsOneWidget);
      }, variant: variant);

      testWidgets('settings in english with an update available', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        state.settings.locale = 'en';
        state.availableUpdate = ReleaseInfo(
          version: '1.1.0',
          notes: '- Faster connect\n- AmneziaWG fixes',
          pageUrl: releasesPage,
        );
        await pumpApp(tester, state, size: size, tab: ShellTab.settings);
        expect(find.text('Version 1.1.0 is available'), findsWidgets);
        await tester.dragUntilVisible(find.text('What’s new'),
            find.byType(Scrollable).last, const Offset(0, -300));
        expect(find.text('Open the download page'), findsOneWidget);
      }, variant: variant);

      testWidgets('log page', (tester) async {
        final state = makeState(platform: platform, tv: isTv);
        (state.core as FakeCore)
          ..log('INFO sing-box started (0.03s)')
          ..log('ERROR outbound/vless[proxy]: dial tcp: i/o timeout');
        await pumpApp(tester, state, size: size, home: const LogsPage());
        expect(find.textContaining('i/o timeout'), findsOneWidget);
      }, variant: variant);
    });
  }

  group('windows only', () {
    final variant = TargetPlatformVariant.only(TargetPlatform.windows);

    testWidgets('a program group unfolds into its processes; panel rules are shown',
        (tester) async {
      final state = makeState();
      state.settings
        ..locale = 'ru'
        ..themeMode = 'dark';
      state.routing.apps.insert(
          0,
          AppRule(
              name: 'Steam',
              processName: 'steam.exe',
              action: RouteAction.direct,
              processes: List.of(steamGroup.others)));
      state.routing.imported = PanelRouting.fromProfile({
        'Name': 'RU напрямую',
        'GlobalProxy': 'true',
        'DirectSites': ['geosite:category-ru', 'domain:yandex.net'],
        'DirectIp': ['geoip:ru'],
        'BlockSites': ['geosite:category-ads-all'],
      });
      await pumpApp(tester, state, size: desktop, tab: ShellTab.routing);
      expect(find.text('RU напрямую'), findsOneWidget);
      expect(find.textContaining('Напрямую: 3 · Через VPN: 0 · Блок: 1'), findsOneWidget);
      expect(find.textContaining('из ссылки'), findsOneWidget);

      await tester.ensureVisible(find.text('Steam'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.textContaining('9 процессов'), findsOneWidget);
      expect(find.text('steamwebhelper.exe'), findsNothing);
      await tester.tap(find.text('Steam'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(state.routing.apps.first.expanded, isTrue);
      expect(find.text('steamwebhelper.exe'), findsOneWidget);
      expect(state.pendingRestart, isFalse, reason: 'unfolding is only a view');
      await shoot(tester, 'desktop_routing_groups');
      await tester.tap(find.text('Steam'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('steamwebhelper.exe'), findsNothing);

      // Switching the panel rules off is one tap.
      await tester.ensureVisible(find.text('RU напрямую'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('RU напрямую'));
      await tester.pump(const Duration(milliseconds: 300));
      expect(state.routing.usePanelRouting, isFalse);
      expect(state.panelRouting, isNull);
    }, variant: variant);

    testWidgets('the log follows the chosen detail at once', (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      (state.core as FakeCore)
        ..log('+0700 2026-10-11 10:00:00 DEBUG dns: lookup example.com')
        ..log('+0700 2026-10-11 10:00:01 INFO inbound: connection from app')
        ..log('+0700 2026-10-11 10:00:02 ERROR outbound: i/o timeout');
      await pumpApp(tester, state, size: desktop, home: const LogsPage());
      // "Normal" hides the debug line that the core did write.
      expect(find.textContaining('dns: lookup'), findsNothing);
      expect(find.textContaining('connection from app'), findsOneWidget);

      await tester.tap(find.text('обычный'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('только ошибки').last);
      await tester.pumpAndSettle();
      expect(state.settings.logLevel, 'warn');
      expect(find.textContaining('connection from app'), findsNothing);
      expect(find.textContaining('i/o timeout'), findsOneWidget);

      await tester.tap(find.text('только ошибки'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('подробный').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('dns: lookup'), findsOneWidget);
    }, variant: variant);

    testWidgets('the log says what the core\'s line means, in a person\'s words',
        (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      (state.core as FakeCore)
        ..log('ERROR [1] outbound/vless[proxy]: process connection: reality verification failed')
        ..log('ERROR [2] outbound/vless[proxy]: process connection: reality verification failed')
        ..log('E/[3] outbound/vless[proxy]: dial tcp 127.0.0.1:443: connect: connection refused')
        ..log('INFO sing-box started');
      await pumpApp(tester, state, size: desktop, home: const LogsPage());
      // Written out once, under the newest line that calls for it; under the
      // next one, only what it was about.
      expect(find.textContaining('Сервер не прошёл проверку Reality. На запрос ответил'),
          findsOneWidget);
      expect(find.text('Сервер не прошёл проверку Reality'), findsOneWidget);
      expect(find.textContaining('Сервер указывает на само это устройство. На этом устройстве'),
          findsOneWidget);
      // The core's own words stay where they were.
      expect(find.textContaining('reality verification failed'), findsNWidgets(2));
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('replies that keep failing the Reality check are said on the home screen',
        (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      await pumpApp(tester, state, size: desktop);
      await tester.runAsync(state.connect);
      await tester.pump(const Duration(milliseconds: 600));
      const title = 'Сервер не прошёл проверку Reality';
      expect(find.text(title), findsNothing,
          reason: 'not while nothing of the kind happened');

      state.realityFailures = 2;
      state.updateSettings((_) {}, affectsCore: false);
      await tester.pump();
      expect(find.text(title), findsNothing, reason: 'two can be strays');

      state.realityFailures = 3;
      state.updateSettings((_) {}, affectsCore: false);
      await tester.pump();
      expect(find.text(title), findsOneWidget);
      expect(find.textContaining('3 соединения'), findsOneWidget);

      await state.disconnect();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text(title), findsNothing);
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('a connection made without the routing rules says so', (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      state.routingProblem = 'initialize router: parse rule[5]: prefix length out of range';
      await pumpApp(tester, state, size: desktop);
      expect(find.text('Подключено без правил маршрутизации'), findsOneWidget);
      expect(find.textContaining('parse rule[5]'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('servers left out of a subscription are named under it, a description under its server',
        (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      state.subscriptions.single.unsupported = const [
        SkippedServer('NL · MASQUE', 'protocol:masque'),
        SkippedServer('DE · Drive', 'transport:xdrive'),
      ];
      state.profiles.first.description = 'Для мобильной сети';
      await pumpApp(tester, state, size: desktop);
      expect(
          find.text('Не показаны: NL · MASQUE (протокол MASQUE), DE · Drive (транспорт XDRIVE). '
              'Ядро приложения с ними не работает.'),
          findsOneWidget);
      expect(find.textContaining('Для мобильной сети · VLESS'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: variant);

    group('the list of servers', () {
      /// Opens the menu on the row of the server called [name].
      Future<void> menuOf(WidgetTester tester, String name) async {
        await tester.ensureVisible(find.text(name));
        await tester.pump(const Duration(milliseconds: 300));
        final row =
            find.ancestor(of: find.text(name), matching: find.byType(InkWell)).first;
        await tester.tap(find.descendant(of: row, matching: find.byIcon(Icons.more_vert)));
        await tester.pumpAndSettle();
      }

      /// Opens the menu on the header of the group called [name].
      Future<void> headerMenu(WidgetTester tester, String name) async {
        await tester.ensureVisible(find.text(name));
        await tester.pump(const Duration(milliseconds: 300));
        final header =
            find.ancestor(of: find.text(name), matching: find.byType(InkWell));
        await tester.tap(
            find.descendant(of: header.first, matching: find.byIcon(Icons.more_vert)));
        await tester.pumpAndSettle();
      }

      /// Whether the entry [label] of the open menu has its tick on.
      bool ticked(String label) => find
          .descendant(
              of: find.ancestor(of: find.text(label), matching: find.byType(Row)).first,
              matching: find.byIcon(Icons.check_rounded))
          .evaluate()
          .isNotEmpty;

      testWidgets('a long list is searched; a short one has nothing to search for',
          (tester) async {
        final state = makeState();
        state.settings.locale = 'ru';
        await pumpApp(tester, state, size: desktop);
        // Seven servers: looked through faster than typed.
        expect(find.text('Поиск сервера'), findsNothing);

        // From the eighth on there is a search field. The new ones go into
        // a group that is folded.
        final sub = state.subscriptions.single..collapsed = true;
        for (var i = 0; i < 5; i++) {
          final copy = {...state.profiles.last.toJson()}..remove('id');
          state.addProfile(ProxyProfile.fromJson(copy)
            ..name = 'Запасной $i'
            ..subscriptionId = sub.id);
        }
        await tester.pump();
        expect(find.text('Поиск сервера'), findsOneWidget);
        expect(find.text('Запасной 4'), findsNothing, reason: 'the group is folded');

        final field = find.byType(TextField);
        await tester.enterText(field, 'запас');
        await tester.pump(const Duration(milliseconds: 300));
        // What the search finds is shown, whatever the group.
        expect(find.text('Запасной 0'), findsOneWidget);
        expect(find.text('Запасной 4'), findsOneWidget);
        expect(find.text('США · Trojan'), findsNothing);
        expect(find.text('Мои серверы'), findsNothing,
            reason: 'a group where nothing matches is left out');
        expect(state.subscriptions.single.collapsed, isTrue, reason: 'only unfolded to look');

        // By what the panel says of a server too.
        final own = state.profilesOf(null).last..description = 'Только для телефона';
        state.profilesChanged();
        await tester.enterText(field, 'телефона');
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(own.name), findsOneWidget);
        expect(find.text('Запасной 0'), findsNothing);
        expect(find.text('Домашний AmneziaWG'), findsNothing);

        // Nothing at all is said to be nothing, and the search is undone.
        await tester.enterText(field, 'несуществующий');
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('По этому запросу серверов нет'), findsOneWidget);
        await tester.tap(find.text('Сбросить поиск'));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Домашний AmneziaWG'), findsOneWidget);
        expect(find.text('США · Trojan'), findsNothing, reason: 'the group is folded again');
        expect(tester.takeException(), isNull);
      }, variant: variant);

      testWidgets('a server is kept at the top of its group as a favourite', (tester) async {
        final state = makeState();
        state.settings.locale = 'ru';
        await pumpApp(tester, state, size: desktop);
        final sub = state.subscriptions.single;
        final server = state.profilesOf(sub.id).last;
        expect(find.byIcon(Icons.star_rounded), findsNothing);

        await menuOf(tester, server.name);
        expect(find.text('В избранное'), findsOneWidget);
        await tester.tap(find.text('В избранное'));
        await tester.pumpAndSettle();
        expect(state.profilesOf(sub.id).first.name, server.name);
        expect(find.byIcon(Icons.star_rounded), findsOneWidget);

        // And off the same way.
        await menuOf(tester, server.name);
        expect(find.text('Убрать из избранного'), findsOneWidget);
        await tester.tap(find.text('Убрать из избранного'));
        await tester.pumpAndSettle();
        expect(state.profilesOf(sub.id).last.name, server.name);
        expect(find.byIcon(Icons.star_rounded), findsNothing);
        expect(tester.takeException(), isNull);
      }, variant: variant);

      testWidgets('ads are blocked for one server, or for a subscription at once',
          (tester) async {
        final state = makeState();
        state.settings.locale = 'ru';
        await pumpApp(tester, state, size: desktop);
        final sub = state.subscriptions.single;
        final server = state.profilesOf(sub.id).last;

        await menuOf(tester, server.name);
        expect(ticked('Блокировать рекламу'), isFalse, reason: 'nothing is blocked yet');
        await tester.tap(find.text('Блокировать рекламу'));
        await tester.pumpAndSettle();
        expect(state.profilesOf(sub.id).where((p) => p.blockAds).map((p) => p.name),
            [server.name]);

        // The entry of that server now says so.
        await menuOf(tester, server.name);
        expect(ticked('Блокировать рекламу'), isTrue);
        await tester.tapAt(const Offset(5, 5));
        await tester.pumpAndSettle();

        // The subscription's own menu: every server of it at once.
        await headerMenu(tester, 'Hea Premium');
        const every = 'Блокировать рекламу на всех серверах';
        expect(ticked(every), isFalse, reason: 'one of five');
        await tester.tap(find.text(every));
        await tester.pumpAndSettle();
        expect(state.profilesOf(sub.id).every((p) => p.blockAds), isTrue);
        expect(state.profilesOf(null).any((p) => p.blockAds), isFalse,
            reason: 'and nobody else\'s');

        // Ticked, it turns them all off.
        await headerMenu(tester, 'Hea Premium');
        expect(ticked(every), isTrue);
        await tester.tap(find.text(every));
        await tester.pumpAndSettle();
        expect(state.profilesOf(sub.id).any((p) => p.blockAds), isFalse);
        expect(tester.takeException(), isNull);
      }, variant: variant);

      testWidgets('a server that is this device itself says so, in the list and as it arrives',
          (tester) async {
        final state = makeState();
        state.settings.locale = 'ru';
        state.profiles.first.outbound['server'] = 'localhost';
        await pumpApp(tester, state, size: desktop);
        expect(find.textContaining('адрес самого устройства'), findsOneWidget);

        // As it arrives, in a dialog that does not go away by itself.
        await importText(
            tester.element(find.byType(HomePage)),
            'vless://11111111-2222-4333-8444-555555555555@127.0.0.1:443?security=none#panel');
        await tester.pump();
        expect(find.text('Сервер указывает на само это устройство'), findsOneWidget);
        expect(find.textContaining('«panel»'), findsOneWidget);
        await tester.tap(find.text('Понятно'));
        await tester.pumpAndSettle();
        expect(find.text('Сервер указывает на само это устройство'), findsNothing);

        // A server anywhere else is imported without a word about it.
        await importText(
            tester.element(find.byType(HomePage)),
            'vless://11111111-2222-4333-8444-555555555555@203.0.113.9:443?security=none#far');
        await tester.pump();
        expect(find.text('Сервер указывает на само это устройство'), findsNothing);
        expect(state.profiles.last.name, 'far');
      }, variant: variant);
    });

    testWidgets('the mode switch flips between system proxy and VPN', (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      await pumpApp(tester, state, size: desktop);
      expect(state.settings.mode, ConnectionMode.systemProxy);
      expect(find.text('Прокси'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.shield_rounded));
      await tester.pumpAndSettle();
      expect(state.settings.mode, ConnectionMode.tun);
      expect(find.text('VPN'), findsOneWidget);
    }, variant: variant);

    testWidgets('the mode switch says what system proxy mode leaves out', (tester) async {
      final state = makeState();
      state.settings
        ..locale = 'ru'
        ..themeMode = 'dark';
      await pumpApp(tester, state, size: desktop);
      final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.byIcon(Icons.shield_rounded)));
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump(const Duration(milliseconds: 300));
      // Command-line tools ignore the Windows proxy setting; say so up front.
      expect(find.textContaining('консольные программы'), findsOneWidget);
      expect(find.textContaining('включите режим VPN'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('the connect button itself cancels, but not on a double click',
        (tester) async {
      final core = SlowCore();
      final state = makeState(core: core);
      state.settings.locale = 'ru';
      await pumpApp(tester, state, size: desktop);
      await tester.tap(find.byIcon(Icons.power_settings_new_rounded));
      // The click runs on the fake clock while finding free ports is real
      // I/O: let each take a turn until the core is being started.
      for (var i = 0; i < 40 && state.status != CoreStatus.starting; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(state.status, CoreStatus.starting);

      // The second half of a double click arrives right away: ignored.
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 100));
      expect(state.status, CoreStatus.starting);
      expect(core.starts, 1);

      // A click after a moment is meant.
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 800)));
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await tester.pump(const Duration(milliseconds: 300));
      expect(state.status, CoreStatus.stopped);
      expect(state.error, isNull);
    }, variant: variant);

    testWidgets('a start that timed out points at the log', (tester) async {
      final core = SlowCore();
      final state = makeState(core: core);
      state.settings.locale = 'ru';
      await pumpApp(tester, state, size: desktop);
      late Future<void> connecting;
      await tester.runAsync(() async {
        connecting = state.connect();
        await Future<void>.delayed(const Duration(milliseconds: 150));
        core.fail(CoreStartTimeout(const Duration(seconds: 60), ''));
        await connecting;
      });
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('Не удалось подключиться'), findsOneWidget);
      expect(find.textContaining('не запустилось за 60 секунд'), findsOneWidget);
      expect(find.textContaining('Настройки → Журнал'), findsOneWidget);
    }, variant: variant);

    testWidgets('administrator rights are shown next to the mode switch',
        (tester) async {
      final plain = makeState();
      await pumpApp(tester, plain, size: desktop);
      expect(find.byIcon(Icons.admin_panel_settings_rounded), findsNothing);

      final elevated = makeState(elevated: true);
      elevated.settings
        ..locale = 'ru'
        ..mode = ConnectionMode.tun;
      await pumpApp(tester, elevated, size: desktop);
      expect(find.byIcon(Icons.admin_panel_settings_rounded), findsOneWidget);
      await tester.tap(find.text('Настройки'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.ensureVisible(find.text('Запущено с правами администратора'));
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('DNS is picked from a list with a custom entry at the bottom',
        (tester) async {
      final state = makeState();
      state.settings
        ..locale = 'ru'
        ..themeMode = 'dark';
      await pumpApp(tester, state, size: desktop, tab: ShellTab.settings);
      Future<void> openMenu(String title) async {
        await tester.ensureVisible(find.text(title));
        await tester.pumpAndSettle();
        await tester.tap(find.text(title));
        await tester.pumpAndSettle();
      }

      await tester.ensureVisible(find.text('DNS для прямых соединений'));
      await tester.pumpAndSettle();
      expect(find.text('Google · 8.8.8.8'), findsOneWidget);
      expect(find.text('Системный'), findsOneWidget);

      await openMenu('DNS через VPN');
      expect(find.text('Cloudflare · 1.1.1.1'), findsOneWidget);
      expect(find.text('AdGuard · 94.140.14.14 · без рекламы'), findsOneWidget);
      expect(find.text('Cloudflare DoH · https://1.1.1.1/dns-query · шифрованный'),
          findsOneWidget);
      expect(find.text('Указать вручную…'), findsOneWidget);
      await shoot(tester, 'desktop_dns_menu');
      await tester.tap(find.text('Cloudflare · 1.1.1.1'));
      await tester.pumpAndSettle();
      expect(state.settings.remoteDns, '1.1.1.1');
      expect(find.text('Cloudflare · 1.1.1.1'), findsOneWidget, reason: 'now on the tile');

      await openMenu('DNS через VPN');
      await tester.tap(find.text('Указать вручную…'));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)),
          'tls://dns.example');
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      expect(state.settings.remoteDns, 'tls://dns.example');
      expect(find.text('Свой: tls://dns.example'), findsOneWidget);

      // The DNS for direct connections offers the system resolver first.
      await openMenu('DNS для прямых соединений');
      await tester.tap(find.text('Яндекс · 77.88.8.8'));
      await tester.pumpAndSettle();
      expect(state.settings.directDns, '77.88.8.8');
    }, variant: variant);

    testWidgets('folding animates when animations are on', (tester) async {
      final state = makeState();
      state.settings
        ..locale = 'ru'
        ..animations = true;
      await pumpApp(tester, state, size: desktop);
      await tester.tap(find.text('Hea Premium'));
      // Mid-flight the group is on its way out; afterwards it is gone.
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Германия · XHTTP'), findsNothing);
      await tester.tap(find.text('Hea Premium'));
      await tester.pump(const Duration(milliseconds: 60));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('Германия · XHTTP'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('the ping method is chosen in settings', (tester) async {
      final state = makeState();
      state.settings.locale = 'ru';
      await pumpApp(tester, state, size: desktop, tab: ShellTab.settings);
      await tester.dragUntilVisible(find.text('Пинг серверов'),
          find.byType(Scrollable).last, const Offset(0, -250));
      expect(state.settings.pingMode, PingMode.tcp);
      expect(find.textContaining('Время соединения с самим сервером'), findsOneWidget);
      await tester.tap(find.byType(DropdownButton<PingMode>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Через сервер').last);
      await tester.pumpAndSettle();
      expect(state.settings.pingMode, PingMode.url);
      expect(find.textContaining('Время ответа сайта'), findsOneWidget);
      // A display preference: nothing about the connection has to restart.
      expect(state.pendingRestart, isFalse);
    }, variant: variant);

    testWidgets('compact view shows only the essentials and can be left', (tester) async {
      final state = makeState(elevated: true);
      state.settings
        ..locale = 'ru'
        ..themeMode = 'dark'
        ..compactView = true;
      final resizedTo = <bool>[];
      state.onCompactViewChanged = resizedTo.add;
      await pumpApp(tester, state, size: compact);
      await tester.runAsync(state.connect);
      connectedSample(state);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Подключено'), findsOneWidget);
      expect(find.text('4.29 MB/s'), findsOneWidget);
      expect(find.text('Hea Premium'), findsNothing, reason: 'no list in compact view');
      expect(find.text('Маршруты'), findsNothing, reason: 'no navigation either');
      await shoot(tester, 'desktop_compact');

      await tester.tap(find.byIcon(Icons.open_in_full_rounded));
      await tester.pump(const Duration(milliseconds: 300));
      expect(state.compactView, isFalse);
      expect(resizedTo, [false], reason: 'the window is told to grow back');
      await state.disconnect();
      await tester.pump(const Duration(milliseconds: 100));
    }, variant: variant);

    testWidgets('a very small window still lays out', (tester) async {
      final state = makeState();
      await pumpApp(tester, state, size: const Size(380, 520));
      expect(tester.takeException(), isNull);
      await pumpApp(tester, state, size: const Size(700, 420));
      expect(tester.takeException(), isNull);
    }, variant: variant);

    testWidgets('closing asks: cancel, quit or tray', (tester) async {
      final state = makeState();
      state.settings
        ..locale = 'ru'
        ..themeMode = 'dark';
      await pumpApp(tester, state, size: desktop);
      final context = tester.element(find.byType(Shell));

      var answer = askCloseAction(context);
      await tester.pumpAndSettle();
      expect(find.text('Отмена'), findsOneWidget);
      expect(find.text('Закрыть полностью'), findsOneWidget);
      expect(find.text('Свернуть в трей'), findsOneWidget);
      await shoot(tester, 'desktop_close_dialog');
      await tester.tap(find.text('Отмена'));
      await tester.pumpAndSettle();
      expect(await answer, isNull);

      answer = askCloseAction(context);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Закрыть полностью'));
      await tester.pumpAndSettle();
      expect(await answer, (CloseAction.exit, false));

      answer = askCloseAction(context);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Запомнить выбор'));
      await tester.pump();
      await tester.tap(find.text('Свернуть в трей'));
      await tester.pumpAndSettle();
      expect(await answer, (CloseAction.tray, true));
    }, variant: variant);

    testWidgets('hiding the window pauses tickers and elapsed timer', (tester) async {
      final state = makeState(elevated: true);
      state.settings
        ..locale = 'ru'
        ..themeMode = 'dark';
      await pumpApp(tester, state, size: desktop);
      await tester.runAsync(state.connect);
      await tester.pump();

      final homeContext = tester.element(find.byType(HomePage));
      expect(TickerMode.valuesOf(homeContext).enabled, isTrue);

      state.setWindowVisible(false);
      // Settling proves every repeating animation (backdrop drift, power ring)
      // and periodic timer stopped scheduling frames while hidden in the tray.
      await tester.pumpAndSettle();
      expect(TickerMode.valuesOf(homeContext).enabled, isFalse);
      expect(tester.binding.hasScheduledFrame, isFalse);

      state.setWindowVisible(true);
      await tester.pump();
      expect(TickerMode.valuesOf(homeContext).enabled, isTrue);
      expect(tester.binding.hasScheduledFrame, isTrue);

      await state.disconnect();
      await tester.pump(const Duration(milliseconds: 100));
    }, variant: variant);
  });

  group('tv', () {
    final variant = TargetPlatformVariant.only(TargetPlatform.android);

    testWidgets('the remote can reach the power button and the list', (tester) async {
      final state = makeState(platform: CorePlatform.android, tv: true);
      state.settings.locale = 'ru';
      await pumpApp(tester, state, size: tv);
      // The power button takes focus on its own, so OK connects right away
      // without hunting for it with the arrows.
      final before = FocusManager.instance.primaryFocus;
      final focused = before!.context!;
      expect(
        find.ancestor(
            of: find.byElementPredicate((e) => e == focused),
            matching: find.byType(PowerButton)),
        findsOneWidget,
      );

      // Walking right lands on something focusable in the list column.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump(const Duration(milliseconds: 300));
      expect(FocusManager.instance.primaryFocus, isNot(same(before)));
    }, variant: variant);
  });
}
