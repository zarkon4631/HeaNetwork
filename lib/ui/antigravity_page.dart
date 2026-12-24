import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:provider/provider.dart';

import '../core/config/config_builder.dart';
import '../core/models/settings.dart';
import '../core/services/antigravity_check.dart';
import '../core/services/antigravity_patcher.dart';
import '../l10n/strings.dart';
import '../platform/windows/win32.dart' as win32;
import '../state/app_state.dart';
import 'widgets.dart';

class AntigravityPage extends StatefulWidget {
  const AntigravityPage({super.key, this.patcher});

  final AntigravityPatcher? patcher;

  @override
  State<AntigravityPage> createState() => _AntigravityPageState();
}

class _AntigravityPageState extends State<AntigravityPage> {
  final _proxyController = TextEditingController();
  late final _patcher = widget.patcher ?? AntigravityPatcher();
  bool _obscureProxy = true;
  bool _applying = false;
  String? _launching;
  bool _checking = false;
  bool _clientBusy = true;
  String? _inputError;
  String? _clientError;
  String _lastSynced = '';
  GoogleGeoResult? _geoResult;
  List<AntigravityCheckResult>? _results;
  AntigravityClientReport? _clientReport;

  @override
  void initState() {
    super.initState();
    _refreshClient();
  }

  Future<void> _refreshClient() async {
    setState(() {
      _clientBusy = true;
      _clientError = null;
    });
    try {
      final report = await _patcher.inspect();
      if (!mounted) return;
      setState(() => _clientReport = report);
    } on Object catch (e) {
      if (mounted) setState(() => _clientError = '$e');
    } finally {
      if (mounted) setState(() => _clientBusy = false);
    }
  }

  Future<void> _changeClient(bool restore) async {
    if (_clientBusy) return;
    final s = S.of(context);
    final action = restore
        ? s.antigravityClientRestore
        : s.antigravityClientFix;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        icon: const Icon(Icons.build_circle_outlined),
        title: Text(action),
        content: SizedBox(
          width: 460,
          child: Text(s.antigravityClientConfirm),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(s.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(action),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _clientBusy = true;
      _clientError = null;
    });
    try {
      final report = await _patcher.apply(restore: restore);
      if (!mounted) return;
      setState(() {
        _clientReport = report;
        _clientError = report.firstError;
      });
    } on Object catch (e) {
      if (mounted) setState(() => _clientError = '$e');
    } finally {
      if (mounted) setState(() => _clientBusy = false);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final saved = context.read<AppState>().settings.antigravityProxy;
    if (saved != _lastSynced) {
      if (_proxyController.text == _lastSynced) {
        _proxyController.text = saved;
      }
      _lastSynced = saved;
    }
  }

  @override
  void dispose() {
    _proxyController.dispose();
    super.dispose();
  }

  Future<void> _connectProxy(AppState state) async {
    if (_applying) return;
    final s = S.of(context);
    final raw = _proxyController.text.trim();
    final parsed = AntigravityProxy.tryParse(raw);
    if (parsed == null) {
      setState(() => _inputError = s.antigravityProxyInvalid);
      return;
    }
    setState(() {
      _inputError = null;
      _applying = true;
    });
    try {
      await state.applyAntigravityProxy(raw, enabled: true);
      _lastSynced = parsed.raw;
      if (_proxyController.text != parsed.raw) {
        _proxyController.text = parsed.raw;
      }
    } on FormatException {
      if (mounted) setState(() => _inputError = s.antigravityProxyInvalid);
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  Future<void> _launchTarget({
    required String id,
    required int port,
    required bool running,
    required IconData icon,
    required String restartTitle,
    required String restartConfirm,
    required String launchedMessage,
    required String notFoundMessage,
    required Future<bool> Function(bool restartIfRunning) launch,
  }) async {
    if (_launching != null) return;
    final s = S.of(context);
    if (running) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          icon: Icon(icon),
          title: Text(restartTitle),
          content: SizedBox(
            width: 440,
            child: Text(restartConfirm),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(s.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(s.antigravityRestartAction),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _launching = id);
    try {
      final ok = await launch(running);
      if (!mounted) return;
      showSnack(context, ok ? launchedMessage : notFoundMessage);
    } on Object catch (e) {
      if (mounted) showSnack(context, '$e');
    } finally {
      if (mounted) setState(() => _launching = null);
    }
  }

  Future<void> _launchAntigravity(int port) {
    final s = S.of(context);
    return _launchTarget(
      id: 'antigravity',
      port: port,
      running: _patcher.isAppRunning(),
      icon: Icons.rocket_launch_outlined,
      restartTitle: s.antigravityRestartTitle,
      restartConfirm: s.antigravityRestartConfirm,
      launchedMessage: s.antigravityLaunched(port),
      notFoundMessage: s.antigravityClientNotFound,
      launch: (restart) =>
          _patcher.launchWithProxy(port, restartIfRunning: restart),
    );
  }

  Future<void> _launchGemini(int port) {
    final s = S.of(context);
    return _launchTarget(
      id: 'gemini',
      port: port,
      running: _patcher.isGeminiRunning(),
      icon: Icons.auto_awesome_outlined,
      restartTitle: s.geminiRestartTitle,
      restartConfirm: s.geminiRestartConfirm,
      launchedMessage: s.geminiLaunched(port),
      notFoundMessage: s.geminiNotFound,
      launch: (restart) =>
          _patcher.launchGeminiWithProxy(port, restartIfRunning: restart),
    );
  }

  Future<void> _disconnectProxy(AppState state, {bool clear = false}) async {
    if (_applying) return;
    setState(() {
      _inputError = null;
      _applying = true;
    });
    try {
      final text = clear ? '' : _proxyController.text.trim();
      await state.applyAntigravityProxy(text, enabled: false);
      _lastSynced = state.settings.antigravityProxy;
      if (clear) _proxyController.clear();
    } finally {
      if (mounted) setState(() => _applying = false);
    }
  }

  Future<void> _check(AppState state, AntigravityProxy? proxy) async {
    if (_checking) return;
    final port = state.activeMixedPort;
    if (proxy == null && port == null) return;
    setState(() {
      _checking = true;
      _geoResult = null;
      _results = null;
    });
    final source =
        proxy != null && state.isWindows && Platform.isWindows
            ? win32.defaultRouteAddress()
            : null;
    final geoFuture = checkGoogleGeo(
      httpProxy: proxy,
      proxyPort: proxy == null ? port : null,
      sourceAddress: source,
    );
    final domainFutures = Future.wait([
      for (final domain in antigravityDomains)
        checkAntigravity(
          Uri.https(domain, '/'),
          httpProxy: proxy,
          proxyPort: proxy == null ? port : null,
          sourceAddress: source,
        ),
    ]);
    final geo = await geoFuture;
    final results = await domainFutures;
    if (!mounted) return;
    setState(() {
      _checking = false;
      _geoResult = geo;
      _results = results;
    });
  }

  @override
  Widget build(BuildContext context) {
    final state = context.watch<AppState>();
    final s = S.of(context);
    final scheme = Theme.of(context).colorScheme;
    final st = state.settings;
    final vpnConnected = state.isConnected;
    final tun = state.activeMode == ConnectionMode.tun;

    final savedProxy = st.parsedAntigravityProxy;
    final typedProxy = AntigravityProxy.tryParse(_proxyController.text);
    final dedicatedEnabled = st.antigravityProxyEnabled && savedProxy != null;
    final proxyRunning = state.antigravityProxyRunning;
    final localPort = state.activeAntigravityPort;
    final proxyBusy = _applying || state.antigravityProxyBusy;
    final hasChanged =
        typedProxy != null &&
        (!dedicatedEnabled || typedProxy != savedProxy);
    final checkProxy = dedicatedEnabled ? savedProxy : typedProxy;
    final canCheck = !_checking && (checkProxy != null || vpnConnected);
    final geo = _geoResult;
    final results = _results;

    final IconData statusIcon;
    final Color statusColor;
    final String statusTitle;
    final String statusSubtitle;

    if (dedicatedEnabled) {
      if (proxyBusy) {
        statusIcon = Icons.sync_rounded;
        statusColor = scheme.primary;
        statusTitle = s.antigravityProxyConnecting;
        statusSubtitle = savedProxy.endpoint;
      } else if (state.antigravityError != null) {
        statusIcon = Icons.error_outline_rounded;
        statusColor = scheme.error;
        statusTitle = s.antigravityProxyError;
        statusSubtitle = state.antigravityError!;
      } else if (proxyRunning && localPort != null) {
        statusIcon = Icons.vpn_lock_rounded;
        statusColor = scheme.primary;
        statusTitle = s.antigravityProxyActive;
        final modeLabel = vpnConnected
            ? s.antigravityProxyWithVpn
            : s.antigravityProxyStandalone;
        statusSubtitle = '${savedProxy.endpoint} · 127.0.0.1:$localPort · $modeLabel';
      } else {
        statusIcon = Icons.cloud_off_outlined;
        statusColor = scheme.onSurfaceVariant;
        statusTitle = s.antigravityProxyStopped;
        statusSubtitle = savedProxy.endpoint;
      }
    } else {
      statusIcon =
          vpnConnected ? Icons.vpn_lock_rounded : Icons.cloud_off_outlined;
      statusColor = vpnConnected ? scheme.primary : scheme.onSurfaceVariant;
      statusTitle = vpnConnected
          ? s.antigravityRoutingActive
          : s.antigravityDisconnected;
      statusSubtitle = state.selectedProfile?.name ?? s.noServer;
    }

    return Scaffold(
      backgroundColor: Colors.transparent,
      appBar: AppBar(title: const Text('Antigravity')),
      body: PageBody(
        children: [
          Section(
            title: s.antigravityStatus,
            subtitle: s.antigravityStatusHint,
            children: [
              ListTile(
                leading: proxyBusy
                    ? const SizedBox.square(
                        dimension: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.2),
                      )
                    : Icon(statusIcon, color: statusColor),
                title: Text(statusTitle),
                subtitle: Text(
                  statusSubtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (dedicatedEnabled && proxyRunning && localPort != null) ...[
                _Notice(
                  icon: Icons.check_circle_outline_rounded,
                  color: scheme.primary,
                  text: s.antigravityLocalProxyHint(localPort),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      FilledButton.tonalIcon(
                        onPressed: _launching != null
                            ? null
                            : () => _launchAntigravity(localPort),
                        icon: _launching == 'antigravity'
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.rocket_launch_outlined, size: 18),
                        label: Text(s.antigravityLaunchAction),
                      ),
                      FilledButton.tonalIcon(
                        onPressed: _launching != null
                            ? null
                            : () => _launchGemini(localPort),
                        icon: _launching == 'gemini'
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.auto_awesome_outlined, size: 18),
                        label: Text(s.geminiLaunchAction),
                      ),
                      OutlinedButton.icon(
                        onPressed: () {
                          Clipboard.setData(
                            ClipboardData(text: 'http://127.0.0.1:$localPort'),
                          );
                          showSnack(context, s.copied);
                        },
                        icon: const Icon(Icons.content_copy_rounded, size: 16),
                        label: Text('http://127.0.0.1:$localPort'),
                      ),
                    ],
                  ),
                ),
              ] else if (!dedicatedEnabled && !vpnConnected)
                _Notice(
                  icon: Icons.link_off_rounded,
                  color: scheme.tertiary,
                  text: s.antigravityConnectHint,
                )
              else if (!dedicatedEnabled && vpnConnected && !tun)
                _Notice(
                  icon: Icons.warning_amber_rounded,
                  color: scheme.tertiary,
                  text: s.antigravityTunHint,
                ),
            ],
          ),
          Section(
            title: s.antigravityClientTitle,
            subtitle: s.antigravityClientHint,
            children: [
              ListTile(
                leading: _clientBusy
                    ? const SizedBox.square(
                        dimension: 22,
                        child: CircularProgressIndicator(strokeWidth: 2.2),
                      )
                    : Icon(
                        _clientReport?.isPatched == true
                            ? Icons.verified_outlined
                            : _clientReport?.hasOriginal == true
                            ? Icons.build_circle_outlined
                            : Icons.help_outline_rounded,
                        color: _clientReport?.isPatched == true
                            ? scheme.primary
                            : _clientReport?.hasOriginal == true
                            ? scheme.tertiary
                            : scheme.onSurfaceVariant,
                      ),
                title: Text(
                  _clientBusy && _clientReport == null
                      ? s.antigravityClientChecking
                      : _clientError != null
                      ? s.antigravityClientFailed
                      : _clientReport == null || !_clientReport!.found
                      ? s.antigravityClientNotFound
                      : _clientReport!.hasOriginal
                      ? s.antigravityClientNeedsPatch
                      : _clientReport!.isPatched
                      ? s.antigravityClientPatched
                      : s.antigravityClientUnsupported,
                ),
                subtitle: Text(
                  _clientError ??
                      (_clientReport == null
                          ? s.antigravityClientChecking
                          : !_clientReport!.found
                          ? s.antigravityClientNotFoundHint
                          : _clientReport!.isPatched
                          ? s.antigravityClientPatchedHint
                          : _clientReport!.hasOriginal
                          ? s.antigravityClientNeedsPatchHint
                          : s.antigravityClientUnsupportedHint),
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: !_clientBusy &&
                              _clientReport?.hasOriginal == true
                          ? () => _changeClient(false)
                          : null,
                      icon: const Icon(Icons.build_outlined, size: 18),
                      label: Text(s.antigravityClientFix),
                    ),
                    if (_clientReport?.hasPatched == true)
                      OutlinedButton.icon(
                        onPressed: _clientBusy
                            ? null
                            : () => _changeClient(true),
                        icon: const Icon(Icons.undo_rounded, size: 18),
                        label: Text(s.antigravityClientRestore),
                      ),
                    IconButton(
                      tooltip: s.antigravityClientRefresh,
                      onPressed: _clientBusy ? null : _refreshClient,
                      icon: const Icon(Icons.refresh_rounded),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Section(
            title: s.antigravityProxySection,
            subtitle: s.antigravityProxySectionHint,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                child: TextField(
                  controller: _proxyController,
                  obscureText: _obscureProxy,
                  autocorrect: false,
                  enableSuggestions: false,
                  onChanged: (_) => setState(() => _inputError = null),
                  onSubmitted: (_) => _connectProxy(state),
                  decoration: InputDecoration(
                    labelText: s.antigravityProxyLabel,
                    hintText: s.antigravityProxyHint,
                    errorText: _inputError,
                    prefixIcon: const Icon(Icons.http_rounded),
                    suffixIcon: IconButton(
                      tooltip: _obscureProxy
                          ? s.antigravityShowProxy
                          : s.antigravityHideProxy,
                      onPressed: () =>
                          setState(() => _obscureProxy = !_obscureProxy),
                      icon: Icon(
                        _obscureProxy
                            ? Icons.visibility_outlined
                            : Icons.visibility_off_outlined,
                      ),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: proxyBusy ||
                              _proxyController.text.trim().isEmpty ||
                              (dedicatedEnabled &&
                                  proxyRunning &&
                                  !hasChanged)
                          ? null
                          : () => _connectProxy(state),
                      icon: Icon(
                        dedicatedEnabled && hasChanged
                            ? Icons.check_rounded
                            : Icons.power_settings_new_rounded,
                        size: 18,
                      ),
                      label: Text(
                        dedicatedEnabled && hasChanged
                            ? s.antigravityProxyApply
                            : s.antigravityProxyConnect,
                      ),
                    ),
                    if (dedicatedEnabled)
                      OutlinedButton.icon(
                        onPressed: proxyBusy
                            ? null
                            : () => _disconnectProxy(state),
                        icon: const Icon(Icons.link_off_rounded, size: 18),
                        label: Text(s.antigravityProxyDisconnect),
                      ),
                    if (_proxyController.text.trim().isNotEmpty ||
                        st.antigravityProxy.isNotEmpty)
                      TextButton(
                        onPressed: proxyBusy
                            ? null
                            : () => _disconnectProxy(state, clear: true),
                        child: Text(s.antigravityProxyClear),
                      ),
                  ],
                ),
              ),
            ],
          ),
          Section(
            title: s.antigravityRoutes,
            subtitle: s.antigravityRoutesHint,
            children: [
              for (final domain in [
                ...antigravityDomains,
                'gemini.google.com',
              ])
                ListTile(
                  dense: true,
                  leading: const Icon(Icons.public_rounded, size: 20),
                  title: Text(domain),
                  trailing: Text(
                    dedicatedEnabled ? s.antigravityActionProxy : s.actionVpn,
                  ),
                ),
              const Divider(height: 8),
              ListTile(
                dense: true,
                leading: const Icon(Icons.dns_outlined, size: 20),
                title: Text(s.antigravityDns),
                subtitle: Text(
                  dedicatedEnabled
                      ? antigravityDnsSpec(st.remoteDns)
                      : st.remoteDns,
                ),
              ),
              const ListTile(
                dense: true,
                leading: Icon(Icons.terminal_rounded, size: 20),
                title: Text('Antigravity · agy.exe · Language Server'),
                subtitle: Text(
                  'language_server.exe · language_server_windows_x64.exe',
                ),
              ),
              const ListTile(
                dense: true,
                leading: Icon(Icons.auto_awesome_outlined, size: 20),
                title: Text('Gemini · GeminiAppLauncher.exe'),
                subtitle: Text('Gemini.exe · GeminiConnector.exe'),
              ),
            ],
          ),
          Section(
            title: s.antigravityCheckTitle,
            subtitle: s.antigravityCheckHint,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 6, 16, 12),
                child: FilledButton.tonalIcon(
                  onPressed: canCheck ? () => _check(state, checkProxy) : null,
                  icon: _checking
                      ? const SizedBox.square(
                          dimension: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.network_check_rounded, size: 18),
                  label: Text(_checking ? s.antigravityChecking : s.measure),
                ),
              ),
              if (geo != null)
                ListTile(
                  dense: true,
                  leading: Icon(
                    geo.proxyAuthFailed
                        ? Icons.lock_outline_rounded
                        : geo.unsupported
                        ? Icons.location_off_outlined
                        : geo.countryCode != null
                        ? Icons.public_rounded
                        : Icons.error_outline_rounded,
                    color:
                        geo.proxyAuthFailed ||
                            geo.unsupported ||
                            geo.countryCode == null
                        ? scheme.error
                        : scheme.primary,
                  ),
                  title: Text(
                    geo.countryCode != null
                        ? s.antigravityGeoTitle(geo.countryCode!)
                        : s.antigravityGeoTitleUnknown,
                  ),
                  subtitle: Text(
                    geo.proxyAuthFailed
                        ? s.antigravityProxyAuthFailed
                        : geo.countryCode != null
                        ? (geo.unsupported
                            ? s.antigravityGeoUnsupported(
                                geo.countryCode!,
                                geo.elapsed.inMilliseconds,
                              )
                            : s.antigravityGeoSupported(
                                geo.countryCode!,
                                geo.elapsed.inMilliseconds,
                              ))
                        : (geo.error ?? s.antigravityGeoUnknown),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              if (results != null)
                for (final result in results)
                  ListTile(
                    dense: true,
                    leading: Icon(
                      result.proxyAuthFailed
                          ? Icons.lock_outline_rounded
                          : result.regionBlocked
                          ? Icons.location_off_outlined
                          : result.reachable
                          ? Icons.check_circle_outline_rounded
                          : Icons.error_outline_rounded,
                      color:
                          result.proxyAuthFailed ||
                              result.regionBlocked ||
                              !result.reachable
                          ? scheme.error
                          : scheme.primary,
                    ),
                    title: Text(result.host),
                    subtitle: Text(
                      result.proxyAuthFailed
                          ? s.antigravityProxyAuthFailed
                          : (result.error ??
                              (result.regionBlocked
                                  ? s.antigravityRegionBlocked
                                  : 'HTTP ${result.statusCode} · ${s.antigravityLatency(result.elapsed.inMilliseconds)}')),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(
                  s.antigravityClientNote,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.icon, required this.color, required this.text});

  final IconData icon;
  final Color color;
  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 20, color: color),
          const SizedBox(width: 10),
          Expanded(child: Text(text)),
        ],
      ),
    );
  }
}
