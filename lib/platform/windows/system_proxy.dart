import 'dart:convert';
import 'dart:io';

import '../../core/config/config_builder.dart';
import 'win32.dart';

const _internetSettings =
    r'Software\Microsoft\Windows\CurrentVersion\Internet Settings';

/// Addresses that must never go through the proxy.
const _bypass = 'localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;'
    '172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;'
    '172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;<local>';

/// PAC script that routes only [domains] through `127.0.0.1:[port]` and sends
/// every other host directly, leaving games and other apps untouched.
String buildDedicatedPacScript(
  int port, [
  Iterable<String> domains = dedicatedProxyDomains,
]) {
  final checks = domains
      .map((d) => 'h === "$d" || dnsDomainIs(h, ".$d")')
      .join(' ||\n      ');
  return 'function FindProxyForURL(url, host) {\n'
      '  var h = host.toLowerCase();\n'
      '  if ($checks) {\n'
      '    return "PROXY 127.0.0.1:$port";\n'
      '  }\n'
      '  return "DIRECT";\n'
      '}\n';
}

/// Points the Windows system proxy at the local mixed inbound (or a
/// domain-scoped PAC script) and puts the user's previous settings back
/// afterwards.
///
/// The previous settings live in [backupFile] for as long as the proxy is
/// ours, so a crash can be undone on the next launch ([restore]).
class SystemProxy {
  SystemProxy(this.backupFile, {this.keyPath = _internetSettings, this.notify = true});

  final File backupFile;
  final String keyPath;
  final bool notify;

  RegistryValue get _enable => RegistryValue(keyPath, 'ProxyEnable');
  RegistryValue get _server => RegistryValue(keyPath, 'ProxyServer');
  RegistryValue get _override => RegistryValue(keyPath, 'ProxyOverride');
  RegistryValue get _autoConfig => RegistryValue(keyPath, 'AutoConfigURL');

  bool get isOurs => backupFile.existsSync();

  void _ensureBackup() {
    if (isOurs) return;
    backupFile.parent.createSync(recursive: true);
    backupFile.writeAsStringSync(jsonEncode({
      'enable': _enable.readInt(),
      'server': _server.readString(),
      'override': _override.readString(),
      'autoConfig': _autoConfig.readString(),
    }));
  }

  Map<String, dynamic> _readBackup() {
    try {
      return Map<String, dynamic>.from(
          jsonDecode(backupFile.readAsStringSync()) as Map);
    } on Object {
      return const {};
    }
  }

  void _put(RegistryValue v, Object? old) {
    if (old is String) {
      v.writeString(old);
    } else {
      v.delete();
    }
  }

  /// Enables full Windows system proxy on `127.0.0.1:[port]`.
  /// Clears `AutoConfigURL` so a PAC script cannot bypass the VPN proxy.
  void enable(int port) {
    _ensureBackup();
    _autoConfig.delete();
    _server.writeString('127.0.0.1:$port');
    _override.writeString(_bypass);
    _enable.writeInt(1);
    if (notify) notifyProxySettingsChanged();
  }

  /// Enables only a domain-scoped PAC script via `AutoConfigURL` while keeping
  /// the user's original `ProxyEnable`/`ProxyServer` state intact.
  void enablePac(String pacUrl) {
    _ensureBackup();
    final saved = _readBackup();
    _enable.writeInt((saved['enable'] as num?)?.toInt() ?? 0);
    _put(_server, saved['server']);
    _put(_override, saved['override']);
    _autoConfig.writeString(pacUrl);
    if (notify) notifyProxySettingsChanged();
  }

  /// Restores what was there before [enable] or [enablePac].
  /// No-op if the proxy is not ours.
  void restore() {
    if (!isOurs) return;
    final saved = _readBackup();
    _enable.writeInt((saved['enable'] as num?)?.toInt() ?? 0);
    _put(_server, saved['server']);
    _put(_override, saved['override']);
    _put(_autoConfig, saved['autoConfig']);
    backupFile.deleteSync();
    if (notify) notifyProxySettingsChanged();
  }
}

/// "Start with Windows" through the per-user Run key.
class Autostart {
  const Autostart({this.keyPath = r'Software\Microsoft\Windows\CurrentVersion\Run'});

  final String keyPath;
  static const flag = '--autostart';

  RegistryValue get _value => RegistryValue(keyPath, 'HeaNetwork');

  bool get isEnabled => _value.readString() != null;

  void set(bool enabled, {String? executable}) {
    if (enabled) {
      _value.writeString('"${executable ?? Platform.resolvedExecutable}" $flag');
    } else {
      _value.delete();
    }
  }
}
