import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../core/survero_client.dart';
import 'event_queue.dart';
import 'identity_store.dart';
import 'props.dart';
import 'sdk_settings.dart';
import 'session_tracker.dart';
import 'survero_event.dart';

typedef SurveroEventListener = void Function(SurveroEvent event);

/// The SDK's event core (SDK-011): stamps identity, session and context; queues; sends in batches;
/// retries pending identify/traits; and forwards every event to the sinks. Never throws into the app.
class Tracker {
  static const pendingKey = 'survero_pending_ops';
  static const batchSize = 100;

  final SurveroClient client;
  final IdentityStore identity;
  final SessionTracker session;
  final EventQueue queue;
  final SdkSettings settings;

  /// Changes with [setLocale]; surveys read it on every evaluation.
  EventContext context;
  final DateTime Function() _now;

  /// `init(autocapture: …)`: the app's code wins over the project configuration.
  final Map<String, bool> codeAutocapture;

  /// false in debug builds unless `enableInDebug`: events go to the log and sinks but are not sent.
  final bool sendEnabled;
  final int flushAt;
  final List<SurveroEventListener> _sinks = [];
  Timer? _timer;
  Future<void>? _flushing;

  Tracker({
    required this.client,
    required this.identity,
    required this.session,
    required this.queue,
    required this.context,
    SdkSettings? settings,
    this.codeAutocapture = const {},
    this.sendEnabled = true,
    this.flushAt = 20,
    DateTime Function()? now,
  })  : settings = settings ?? SdkSettings(),
        _now = now ?? DateTime.now;

  /// Is this automatic event on? Code (`init`) first, then the project (dashboard), on by default.
  bool autoEnabled(String name) => codeAutocapture[name] ?? settings.serverAutocapture[name] ?? true;

  bool get optedOut => settings.optedOut;

  /// Loads identity and session, emits `$install` on first open and opens a session.
  Future<void> start({Duration? flushInterval = const Duration(seconds: 15)}) async {
    await identity.load();
    await session.load();
    await settings.load();
    if (identity.isNewInstall) await _record(r'$install', const {});
    await _touchSession(_now());
    if (flushInterval != null) {
      _timer = Timer.periodic(flushInterval, (_) => flush());
    }
  }

  void addSink(SurveroEventListener sink) => _sinks.add(sink);
  void removeSink(SurveroEventListener sink) => _sinks.remove(sink);

  /// Records an app event. Invalid names are dropped with a warning in debug (does not throw).
  Future<void> track(String name, [Map<String, Object?>? props]) async {
    try {
      if (!eventNamePattern.hasMatch(name)) {
        debugPrint('Survero: ignored event "$name": names must be snake_case, ≤ 40 chars');
        return;
      }
      await _touchSession(_now());
      await _record(name, sanitizeProps(props));
      if (queue.length >= flushAt) unawaited(flush());
    } catch (e) {
      debugPrint('Survero: track failed: $e');
    }
  }

  /// System events (`$survey_*`): for the SDK itself only.
  Future<void> trackSystem(String name, Map<String, Object?> props) async {
    try {
      await _touchSession(_now());
      await _record(name, sanitizeProps(props));
    } catch (e) {
      debugPrint('Survero: track failed: $e');
    }
  }

  Future<void> screen(String name, [Map<String, Object?>? props]) async {
    try {
      await _touchSession(_now());
      await _record(r'$screen', {...sanitizeProps(props), 'name': name});
    } catch (e) {
      debugPrint('Survero: screen failed: $e');
    }
  }

  /// The app's language (when it is not the system one). null = back to the system language.
  Future<void> setLocale(String? locale, {required String? systemLocale}) async {
    try {
      final value = locale?.trim().replaceAll('_', '-');
      final clean = value == null || value.isEmpty ? null : (value.length > 35 ? value.substring(0, 35) : value);
      await settings.setLocale(clean);
      context = context.withLocale(clean, systemLocale: systemLocale);
    } catch (e) {
      debugPrint('Survero: setLocale failed: $e');
    }
  }

  /// Opt-out: nothing more is recorded or sent from this device until [optIn]. What was pending is discarded.
  Future<void> optOut() async {
    try {
      await settings.setOptedOut(true);
      await queue.clear();
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(pendingKey);
    } catch (e) {
      debugPrint('Survero: optOut failed: $e');
    }
  }

  Future<void> optIn() => settings.setOptedOut(false);

  /// A system event recorded once per install for [key] (experiment exposure, internal device…).
  Future<void> trackOnce(String key, String name, Map<String, Object?> props) async {
    try {
      if (optedOut) return;
      if (!await settings.once(key)) return;
      await trackSystem(name, props);
      unawaited(flush());
    } catch (e) {
      debugPrint('Survero: track failed: $e');
    }
  }

  /// Device → user alias (does not rewrite events). Subsequent events carry the user_id.
  /// [awaitSend] false: the user is set locally right away and the alias is sent in the background (used by init, so
  /// a slow network never holds the app's startup).
  Future<void> identify(String userId, {bool awaitSend = true}) async {
    try {
      final id = userId.trim();
      if (id.isEmpty || id.length > 128) return;
      if (identity.userId == id) return;
      await identity.setUserId(id);
      final send = _sendOrKeep({'op': 'identify', 'device_id': identity.deviceId, 'user_id': id});
      if (awaitSend) {
        await send;
      } else {
        unawaited(send.catchError((Object e) => debugPrint('Survero: identify failed: $e')));
      }
    } catch (e) {
      debugPrint('Survero: identify failed: $e');
    }
  }

  /// App logout: subsequent events are anonymous again (same device_id).
  Future<void> reset() async {
    try {
      await identity.setUserId(null);
    } catch (_) {}
  }

  /// Traits of the current identity (user_id if known, otherwise the device). A null value deletes the key.
  Future<void> setTraits(Map<String, Object?> traits) async {
    try {
      final clean = <String, Object?>{};
      traits.forEach((key, value) {
        if (!traitKeyPattern.hasMatch(key)) {
          debugPrint('Survero: ignored trait "$key": keys must be snake_case, ≤ 40 chars');
          return;
        }
        if (value == null || value is num || value is String) {
          clean[key] = value is String && value.length > 256 ? value.substring(0, 256) : value;
        } else if (value is bool) {
          clean[key] = value;
        } else {
          clean[key] = value.toString();
        }
      });
      if (clean.isEmpty) return;
      await _sendOrKeep({
        'op': 'traits',
        'device_id': identity.deviceId,
        'user_id': ?identity.userId,
        'traits': clean,
      });
    } catch (e) {
      debugPrint('Survero: setTraits failed: $e');
    }
  }

  /// Sends pending data: identity operations first (the alias before the events), then events in
  /// batches of 100. Concurrent calls share the same send.
  Future<void> flush() {
    return _flushing ??= _flush().whenComplete(() => _flushing = null);
  }

  Future<void> _flush() async {
    if (!sendEnabled || optedOut) return;
    try {
      await _flushPendingOps();
      while (true) {
        final batch = await queue.peek(batchSize);
        if (batch.isEmpty) return;
        final outcome = await client.postEvents(batch.map((e) => e.toJson(context)).toList());
        if (outcome == SendOutcome.retry) return; // se reintenta en el próximo flush
        if (outcome == SendOutcome.drop) debugPrint('Survero: ${batch.length} event(s) rejected by the API');
        await queue.remove(batch.map((e) => e.eventId));
      }
    } catch (e) {
      debugPrint('Survero: flush failed: $e');
    }
  }

  /// The app goes to background: the last activity is saved and a send is attempted.
  Future<void> onBackground() async {
    try {
      await session.keepAlive(_now());
    } catch (_) {}
    await flush();
  }

  /// The app comes back: if more than 30 min passed, the previous session is closed and a new one opened.
  Future<void> onForeground() => _touchSession(_now());

  void dispose() {
    _timer?.cancel();
    _timer = null;
  }

  // ── internos ──

  Future<void> _touchSession(DateTime now) async {
    final change = await session.touch(now);
    if (change == null) return;
    if (change.endedSessionId != null) {
      await _record(
        r'$session_ended',
        {if (change.endedDuration != null) 'duration_s': change.endedDuration!.inSeconds},
        sessionId: change.endedSessionId,
        at: change.endedAt,
      );
    }
    await _record(r'$session_started', const {}, sessionId: change.startedSessionId, at: now);
  }

  Future<void> _record(String name, Map<String, Object?> props, {String? sessionId, DateTime? at}) async {
    if (optedOut) return;
    if (autoEvents.contains(name) && !autoEnabled(name)) return;
    final when = at ?? _now();
    final event = SurveroEvent(
      eventId: const Uuid().v4(),
      name: name,
      props: props,
      clientTs: when,
      deviceId: identity.deviceId,
      userId: identity.userId,
      sessionId: sessionId ?? session.sessionId,
      tzOffsetMin: when.isUtc ? _now().timeZoneOffset.inMinutes : when.timeZoneOffset.inMinutes,
    );
    for (final sink in List.of(_sinks)) {
      try {
        sink(event);
      } catch (e) {
        debugPrint('Survero: sink failed: $e');
      }
    }
    if (!sendEnabled) {
      debugPrint('Survero (debug, not sent): $event');
      return;
    }
    await queue.add(event);
  }

  /// Sends an operation (identify, traits, survey exposure or response); with no network it stays pending and is
  /// retried on the next flush. Responses are idempotent on the server (one per identity).
  Future<void> sendOrKeep(Map<String, Object?> op) => _sendOrKeep(op);

  Future<void> _sendOrKeep(Map<String, Object?> op) async {
    if (optedOut) return;
    if (!sendEnabled) {
      debugPrint('Survero (debug, not sent): ${op['op']}');
      return;
    }
    if (await _sendOp(op) == SendOutcome.retry) {
      final prefs = await SharedPreferences.getInstance();
      final pending = prefs.getStringList(pendingKey) ?? <String>[];
      pending.add(jsonEncode(op));
      await prefs.setStringList(pendingKey, pending.length > 50 ? pending.sublist(pending.length - 50) : pending);
    }
  }

  Future<SendOutcome> _sendOp(Map<String, Object?> op) {
    final body = Map<String, Object?>.from(op['body'] as Map? ?? const {});
    if (op['op'] == 'exposure') return client.postExposure(op['survey_id'] as String, body);
    if (op['op'] == 'survey_response') return client.postSurveyResponse(op['survey_id'] as String, body);
    if (op['op'] == 'identify') {
      return client.identify(deviceId: op['device_id'] as String, userId: op['user_id'] as String);
    }
    if (op['op'] == 'alias') {
      return client.alias(deviceId: op['device_id'] as String, aliasDeviceId: op['alias_device_id'] as String);
    }
    return client.setTraits(
      deviceId: op['device_id'] as String,
      userId: op['user_id'] as String?,
      traits: Map<String, Object?>.from(op['traits'] as Map),
    );
  }

  Future<void> _flushPendingOps() async {
    final prefs = await SharedPreferences.getInstance();
    final pending = prefs.getStringList(pendingKey) ?? const <String>[];
    if (pending.isEmpty) return;
    final remaining = <String>[];
    for (final raw in pending) {
      try {
        final op = Map<String, Object?>.from(jsonDecode(raw) as Map);
        if (await _sendOp(op) == SendOutcome.retry) remaining.add(raw);
      } catch (_) {}
    }
    await prefs.setStringList(pendingKey, remaining);
  }
}
