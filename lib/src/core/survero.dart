import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import '../models/models.dart';
import '../ui/star_rating_modal.dart';
import '../utils/device_info_collector.dart';
import 'survero_client.dart';
import '../events/event_queue.dart';
import '../events/identity_store.dart';
import '../events/sdk_settings.dart';
import '../events/session_tracker.dart';
import '../events/survero_event.dart';
import '../events/tracker.dart';
import '../surveys/survero_surveys.dart';

/// SDK entry point.
///
/// ```dart
/// // Once, at startup. The project's PUBLIC key (pk_); never a secret key (sk_) in an app.
/// await Survero.init(apiKey: 'pk_live_xxxxxxxx', appVersion: '2.4.0');
///
/// Survero.track('story_completed', {'story': 'abc', 'duration': 42});
/// Survero.identify('user-123');            // on login
/// Survero.setTraits({'plan': 'premium'});
/// Survero.setLocale('es');                 // the app's language, if it is not the system one
/// Survero.exposure('paywall_why', 'why_screen'); // experiment arm the app assigned
/// Survero.surveys.show('sean-ellis');
/// ```
///
/// None of this throws into the app: an event or a survey never breaks the screen that triggered it.
class Survero {
  static SurveroClient? _client;
  static Tracker? _tracker;
  static _LifecycleObserver? _observer;
  static String? _appVersion;
  static const String sdkVersion = '0.5.1';

  /// Llamadas hechas antes de que init termine (PROD-038): se ejecutan en orden al terminar. Tope 100, como el SDK web.
  static final List<Future<void> Function(Tracker)> _early = [];
  static bool _ready = false;
  static bool _earlyWarned = false;
  static const _maxEarly = 100;

  /// Surveys v2: `Survero.surveys.show('sean-ellis')`, automatic triggering by event, theme and custom renderer.
  static final SurveroSurveys surveys = SurveroSurveys.internal();

  Survero._();

  static bool get isInitialized => _client != null;

  /// Tests only: the HTTP client [init] uses.
  @visibleForTesting
  static http.Client? debugHttpClient;

  /// Initializes the SDK. Call it once at startup.
  ///
  /// - [userId]: if the app already knows the user (same as calling [identify]).
  /// - [enableInDebug]: in debug builds events are NOT sent (only log and sinks) unless this is true;
  ///   so QA reinstalls do not inflate the data. Surveys always work.
  /// - [locale]: the app's language if it differs from the system one (same as [setLocale]).
  /// - [autocapture]: turn automatic events on or off (`{r'$screen': false}`). Keys: `$install`, `$session_started`,
  ///   `$session_ended`, `$screen`. This wins over the project setting in the dashboard. Without `$install` and
  ///   `$session_started` the default retention cannot be measured.
  /// - [excludeEmulators]: emulators and simulators are marked as test devices and left out of the metrics.
  static Future<void> init({
    required String apiKey,
    String? baseUrl,
    String? appVersion,
    String? userId,
    String? locale,
    Map<String, bool> autocapture = const {},
    bool excludeEmulators = true,
    bool enableInDebug = false,
    Duration flushInterval = const Duration(seconds: 15),
  }) async {
    if (apiKey.startsWith('sk_')) {
      // Fail-soft: no se lanza, pero el servidor rechaza las sk_ en /sdk/* y la clave quedaría expuesta.
      debugPrint(
        'Survero: you passed a SECRET key (sk_). Apps must use the project PUBLIC key (pk_): '
        'secret keys can be extracted from the app and the API rejects them on SDK routes.',
      );
    }
    dispose();
    final client = SurveroClient(apiKey: apiKey, baseUrl: baseUrl ?? 'https://api.survero.com/api/v1', httpClient: debugHttpClient);
    _client = client;
    _appVersion = appVersion;

    try {
      final device = await DeviceInfoCollector.collect();
      final tracker = Tracker(
        client: client,
        identity: IdentityStore(),
        session: SessionTracker(),
        queue: EventQueue(),
        context: EventContext(
          platform: DeviceInfoCollector.platformName(),
          sdkVersion: 'flutter/$sdkVersion',
          appVersion: appVersion,
          locale: device.locale,
          country: EventContext.countryFromLocale(device.locale),
        ),
        codeAutocapture: autocapture,
        sendEnabled: !kDebugMode || enableInDebug,
      );
      _tracker = tracker;
      await tracker.start(flushInterval: flushInterval);
      // Idioma: el de init, o el último que puso la app con setLocale.
      final appLocale = locale ?? tracker.settings.locale;
      if (appLocale != null) await tracker.setLocale(appLocale, systemLocale: device.locale);
      if (excludeEmulators && !device.isPhysicalDevice) {
        unawaited(tracker.trackOnce('internal', r'$internal_device', {'reason': 'test', 'detected': 'emulator'}));
      }
      // Configuración del proyecto (eventos automáticos): vale desde el próximo arranque si llega tarde.
      unawaited(client.getSdkConfig().then((config) async {
        if (config != null) await tracker.settings.saveServerConfig(config);
      }));
      surveys.bind(tracker: tracker, client: client, context: tracker.context);
      // PROD-037: el usuario queda puesto ya, pero el envío del identify no se espera (sin red, init no se cuelga).
      if (userId != null) await tracker.identify(userId, awaitSend: false);
      _observer = _LifecycleObserver(tracker);
      WidgetsBinding.instance.addObserver(_observer!);
      await _replayEarly(tracker);
      _ready = true;
      unawaited(tracker.flush());
    } catch (e) {
      debugPrint('Survero: event tracking unavailable: $e');
    }

    // Respuestas que no se pudieron enviar en sesiones anteriores.
    unawaited(client.flushOfflineQueue().catchError((Object e) => debugPrint('Survero: $e')));
  }

  /// Runs now, or (before init finishes) keeps the call and runs it in order when init is done.
  static Future<void> _with(Future<void> Function(Tracker t) fn) async {
    final t = _tracker;
    if (t != null && _ready) return fn(t);
    if (_early.length >= _maxEarly) {
      if (!_earlyWarned) {
        _earlyWarned = true;
        debugPrint('Survero: more than $_maxEarly calls before init finished; dropping the rest. Call Survero.init() at startup.');
      }
      return;
    }
    _early.add(fn);
  }

  static Future<void> _replayEarly(Tracker tracker) async {
    while (_early.isNotEmpty) {
      final batch = List.of(_early);
      _early.clear();
      for (final fn in batch) {
        try {
          await fn(tracker);
        } catch (e) {
          debugPrint('Survero: $e');
        }
      }
    }
  }

  /// Records an event. Name in snake_case (≤ 40). Booleans are sent as 0/1. Calls made before [init] finishes are
  /// kept (up to 100) and sent when it is done.
  static Future<void> track(String name, [Map<String, Object?>? props]) => _with((t) => t.track(name, props));

  /// Records a screen view (`$screen` event with `name`).
  static Future<void> screen(String name, [Map<String, Object?>? props]) => _with((t) => t.screen(name, props));

  /// Links this device to an app user. It does not rewrite history: Survero resolves identity
  /// at read time, so what happened before login is attributed to the user.
  static Future<void> identify(String userId) => _with((t) => t.identify(userId));

  /// The app's language when it is not the system one (an in-app language picker). Events and surveys use it from
  /// now on and it is remembered across launches. `null` goes back to the system language.
  static Future<void> setLocale(String? locale) =>
      _with((t) => t.setLocale(locale, systemLocale: DeviceInfoCollector.systemLocale()));

  /// The language Survero is using now (the app's, or the system one).
  static String? get locale => _tracker?.context.locale;

  /// The user said no to analytics: nothing more is recorded or sent from this device and surveys are not shown,
  /// until [optIn]. Remembered across launches. To delete what was already sent, use
  /// `DELETE /v1/people/{user_id}` from your server.
  static Future<void> optOut() => _with((t) => t.optOut());

  static Future<void> optIn() => _with((t) => t.optIn());

  static bool get isOptedOut => _tracker?.optedOut ?? false;

  /// The user saw [arm] of [experiment] (the app assigns arms; Survero reads them). Sent once per install and arm:
  /// call it every time the experiment is shown, it does not duplicate. Read with `group_by: experiment.<name>`.
  static Future<void> exposure(String experiment, String arm) async {
    final ok = RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$');
    if (!ok.hasMatch(experiment) || arm.isEmpty || arm.length > 64) {
      debugPrint('Survero: ignored exposure: experiment must be lowercase (a-z, 0-9, _ or -), arm 1–64 chars');
      return;
    }
    await _with((t) => t.trackOnce('exposure:$experiment:$arm', r'$experiment_exposure', {'experiment': experiment, 'arm': arm}));
  }

  /// This device is the team's, QA's or a store robot's: it leaves every metric (also past data).
  /// [reason]: `internal`, `test` or `bot`.
  static Future<void> markInternal({String reason = 'internal'}) async {
    const reasons = {'internal', 'test', 'bot'};
    await _with((t) => t.trackOnce('internal', r'$internal_device', {'reason': reasons.contains(reason) ? reason : 'internal'}));
  }

  /// Android: the Play Store install referrer (the links' `utm_source`, `utm_medium` and `referral_code`). The first
  /// one stays as the person's install source (traits `install_source`, `install_medium`, `install_code`). If it
  /// carries `survero_web_id` (a store link built with the web SDK's `Survero.storeUrl`), the web visitor and this
  /// install become one person.
  /// Read it with a plugin such as `play_install_referrer` and pass the raw string.
  static Future<void> setInstallReferrer(String referrer) async {
    final props = parseInstallReferrer(referrer);
    if (props.isEmpty) return;
    await _with((t) => t.trackOnce('install_referrer', r'$install_referrer', props));
  }

  /// The person came from your website: [webId] is the browser's anonymous id (`Survero.anonymousId()` /
  /// `Survero.storeUrl` in the web SDK). From now on the web visits and this install read as one person, so a funnel
  /// landing → quiz → install → trial works. On Android it arrives on its own in the install referrer
  /// ([setInstallReferrer]); on iOS pass it yourself when it reaches the app (a link, your backend…).
  static Future<void> linkWebVisitor(String webId) async {
    final id = webId.trim().toLowerCase();
    if (!RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$').hasMatch(id)) {
      debugPrint('Survero: linkWebVisitor needs the web SDK anonymous id (a UUID); ignored "$webId"');
      return;
    }
    await _with((t) => t.sendOrKeep({'op': 'alias', 'device_id': t.identity.deviceId, 'alias_device_id': id}));
  }

  /// Logout: subsequent events are anonymous again.
  static Future<void> reset() => _with((t) => t.reset());

  /// User traits (or device traits, if there is no identify yet). `null` deletes the key.
  static Future<void> setTraits(Map<String, Object?> traits) => _with((t) => t.setTraits(traits));

  static Future<void> setTrait(String key, Object? value) => setTraits({key: value});

  /// Sends pending data now (this also happens on its own every 15 s, at 20 events and when going to background).
  static Future<void> flush() => _with((t) => t.flush());

  /// Forwards every event to another tool (e.g. Firebase Analytics).
  static void addSink(SurveroEventListener sink) => _with((t) async => t.addSink(sink));

  static void removeSink(SurveroEventListener sink) => _tracker?.removeSink(sink);

  /// Star survey by id (0.1–0.3 API). For v2 surveys use [surveys]: `Survero.surveys.show(slug)`.
  @Deprecated('Use Survero.surveys.show(slug): it applies eligibility rules and caps')
  static Future<void> show({
    required BuildContext context,
    required String surveyId,
    void Function(SurveroResponse response)? onComplete,
    VoidCallback? onDismiss,
  }) async {
    final client = _client;
    if (client == null) {
      debugPrint('Survero: call Survero.init() before Survero.show()');
      return;
    }

    final SurveyConfig config;
    try {
      config = await client.getSurveyConfig(surveyId);
    } catch (e) {
      debugPrint('Survero: Failed to load survey config: $e');
      return;
    }

    if (!config.isActive) {
      debugPrint('Survero: Survey $surveyId is not active');
      return;
    }

    if (!context.mounted) return;
    final deviceInfo = await DeviceInfoCollector.collect();
    if (!context.mounted) return;

    final result = await showModalBottomSheet<SurveroResponse>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => StarRatingModal(config: config),
    );

    if (result != null) {
      final payload = buildResponsePayload(
        surveyId: surveyId,
        response: result,
        device: deviceInfo,
        appVersion: _appVersion,
        sdkVersion: sdkVersion,
        sessionId: _tracker?.session.sessionId,
      );

      try {
        await client.submitResponse(payload);
      } catch (e) {
        debugPrint('Survero: Failed to submit response: $e');
      }

      onComplete?.call(result);
    } else {
      onDismiss?.call();
    }
  }

  /// Deletes the cached survey configurations.
  static Future<void> clearCache() async => _client?.clearCache();

  /// Releases the SDK (tests, project switch). Pending events stay on disk.
  static void dispose() {
    if (_observer != null) {
      WidgetsBinding.instance.removeObserver(_observer!);
      _observer = null;
    }
    surveys.unbind();
    _tracker?.dispose();
    _tracker = null;
    _ready = false;
    _client?.dispose();
    _client = null;
  }
}

class _LifecycleObserver with WidgetsBindingObserver {
  final Tracker tracker;
  _LifecycleObserver(this.tracker);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(tracker.onForeground());
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        unawaited(tracker.onBackground());
      case AppLifecycleState.inactive:
        break;
    }
  }
}

/// Body of `POST /sdk/responses` (the API's snake_case contract).
@visibleForTesting
Map<String, dynamic> buildResponsePayload({
  required String surveyId,
  required SurveroResponse response,
  required DeviceMetadata device,
  String? appVersion,
  required String sdkVersion,
  String? sessionId,
}) {
  final comment = response.comment?.trim();
  return {
    'survey_id': surveyId,
    'rating': response.rating,
    if (comment != null && comment.isNotEmpty) 'comment': comment,
    'device_os': device.deviceOs,
    'device_model': device.deviceModel,
    'app_version': ?appVersion,
    'sdk_version': sdkVersion,
    'locale': device.locale,
    'session_id': ?sessionId,
  };
}
