import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Events the SDK records on its own (they can be turned off one by one in `init` or from the dashboard).
const autoEvents = [r'$install', r'$session_started', r'$session_ended', r'$screen'];

/// Persistent SDK state that is not identity: opt-out, the language set by the app, the project configuration
/// read from the server and one-time events (experiment exposures, internal device).
class SdkSettings {
  static const _optOutKey = 'survero_opt_out';
  static const _localeKey = 'survero_locale';
  static const _configKey = 'survero_sdk_config';
  static const _onceKey = 'survero_once';

  bool optedOut = false;
  String? locale;

  /// Automatic events turned off by the project (dashboard). The `init(autocapture:)` code wins over this.
  Map<String, bool> serverAutocapture = const {};
  Set<String> _once = {};

  Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      optedOut = prefs.getBool(_optOutKey) ?? false;
      locale = prefs.getString(_localeKey);
      final raw = prefs.getString(_configKey);
      if (raw != null) serverAutocapture = parseAutocapture(jsonDecode(raw));
      _once = {...(prefs.getStringList(_onceKey) ?? const <String>[])};
    } catch (_) {}
  }

  Future<void> setOptedOut(bool value) async {
    optedOut = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_optOutKey, value);
    } catch (_) {}
  }

  Future<void> setLocale(String? value) async {
    locale = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      if (value == null) {
        await prefs.remove(_localeKey);
      } else {
        await prefs.setString(_localeKey, value);
      }
    } catch (_) {}
  }

  Future<void> saveServerConfig(Map<String, dynamic> config) async {
    serverAutocapture = parseAutocapture(config);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_configKey, jsonEncode(config));
    } catch (_) {}
  }

  /// true the first time for [key] on this install; false afterwards.
  Future<bool> once(String key) async {
    if (_once.contains(key)) return false;
    _once.add(key);
    try {
      final prefs = await SharedPreferences.getInstance();
      final list = _once.toList();
      await prefs.setStringList(_onceKey, list.length > 200 ? list.sublist(list.length - 200) : list);
    } catch (_) {}
    return true;
  }

  static Map<String, bool> parseAutocapture(Object? config) {
    final auto = config is Map ? config['autocapture'] : null;
    if (auto is! Map) return const {};
    return {
      for (final entry in auto.entries)
        if (entry.value is bool && autoEvents.contains(entry.key)) '${entry.key}': entry.value as bool,
    };
  }
}

/// Play Store referrer (`utm_source=whatsapp&utm_medium=invite&referral_code=ANA42`) → the props Survero reads.
Map<String, String> parseInstallReferrer(String raw) {
  // survero_web_id: el id anónimo del navegador (Survero.storeUrl en el SDK web): une el embudo web con la app.
  const keys = {'utm_source', 'utm_medium', 'utm_campaign', 'utm_content', 'utm_term', 'referral_code', 'survero_web_id'};
  try {
    final params = Uri.splitQueryString(raw.startsWith('?') ? raw.substring(1) : raw);
    return {
      for (final entry in params.entries)
        if (keys.contains(entry.key) && entry.value.isNotEmpty)
          entry.key: entry.value.length > 100 ? entry.value.substring(0, 100) : entry.value,
    };
  } catch (_) {
    return const {};
  }
}
