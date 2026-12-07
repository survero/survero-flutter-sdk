import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:survero/src/core/survero_client.dart';
import 'package:survero/src/events/event_queue.dart';
import 'package:survero/src/events/identity_store.dart';
import 'package:survero/src/events/sdk_settings.dart';
import 'package:survero/src/events/session_tracker.dart';
import 'package:survero/src/events/survero_event.dart';
import 'package:survero/src/events/tracker.dart';

/// 0.5.0 (release Shadow English): setLocale, opt-out, eventos automáticos, exposiciones, dispositivo interno,
/// desfase horario y referrer de instalación.
void main() {
  late List<Map<String, dynamic>> events;
  late http.Client http_;
  late DateTime now;

  Tracker build({Map<String, bool> autocapture = const {}}) => Tracker(
        client: SurveroClient(apiKey: 'pk_live_test', baseUrl: 'https://api.test/api/v1', httpClient: http_),
        identity: IdentityStore(),
        session: SessionTracker(),
        queue: EventQueue(now: () => now),
        context: const EventContext(platform: 'android', sdkVersion: 'flutter/0.5.0', locale: 'en-US', country: 'US'),
        codeAutocapture: autocapture,
        now: () => now,
      );
  List<String> names() => events.map((e) => e['event_name'] as String).toList();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    events = [];
    now = DateTime(2026, 12, 7, 22, 30); // hora local del proceso de pruebas
    http_ = MockClient((request) async {
      if (request.url.path.endsWith('/sdk/events')) {
        events.addAll(((jsonDecode(request.body) as Map)['events'] as List).cast<Map<String, dynamic>>());
      }
      return http.Response('{}', 202);
    });
  });

  test('cada evento lleva el desfase horario del teléfono', () async {
    final t = build();
    await t.start(flushInterval: null);
    await t.flush();
    expect(events.first['tz_offset_min'], now.timeZoneOffset.inMinutes);
  });

  test('setLocale cambia el idioma (y el país solo si trae región), se recuerda y null vuelve al del sistema', () async {
    final t = build();
    await t.start(flushInterval: null);
    await t.setLocale('es', systemLocale: 'en-US');
    expect(t.context.locale, 'es');
    expect(t.context.country, 'US');
    await t.setLocale('pt_BR', systemLocale: 'en-US');
    expect(t.context.locale, 'pt-BR');
    expect(t.context.country, 'BR');
    await t.track('lesson_completed');
    await t.flush();
    expect(events.last['locale'], 'pt-BR');

    final again = build();
    await again.start(flushInterval: null);
    expect(again.settings.locale, 'pt-BR');
    await again.setLocale(null, systemLocale: 'en-US');
    expect(again.context.locale, 'en-US');
  });

  test('optOut: no registra ni envía nada (tampoco lo pendiente) hasta optIn, y se recuerda', () async {
    final t = build();
    await t.start(flushInterval: null);
    await t.track('before');
    await t.optOut();
    await t.track('during');
    await t.flush();
    expect(events, isEmpty);

    final again = build();
    await again.start(flushInterval: null);
    expect(again.optedOut, isTrue);
    await again.optIn();
    await again.track('after');
    await again.flush();
    expect(names(), ['after']);
  });

  test('eventos automáticos: el código manda sobre el proyecto; el proyecto apaga lo que el código no fija', () async {
    SharedPreferences.setMockInitialValues({
      'survero_sdk_config': jsonEncode({
        'autocapture': {r'$screen': false, r'$session_started': false},
      }),
    });
    final t = build(autocapture: {r'$session_started': true});
    await t.start(flushInterval: null);
    await t.screen('home');
    await t.track('lesson_completed');
    await t.flush();
    expect(names(), [r'$install', r'$session_started', 'lesson_completed']);
  });

  test('exposición e interno: una sola vez por instalación', () async {
    final t = build();
    await t.start(flushInterval: null);
    for (var i = 0; i < 3; i++) {
      await t.trackOnce('exposure:paywall_why:why_screen', r'$experiment_exposure', {'experiment': 'paywall_why', 'arm': 'why_screen'});
    }
    await t.trackOnce('internal', r'$internal_device', {'reason': 'test'});
    await t.trackOnce('internal', r'$internal_device', {'reason': 'bot'});
    await t.flush();
    expect(names().where((n) => n == r'$experiment_exposure'), hasLength(1));
    expect(events.where((e) => e['event_name'] == r'$internal_device').single['props'], {'reason': 'test'});
  });

  test('referrer de Play → props que Survero lee', () {
    expect(parseInstallReferrer('utm_source=whatsapp&utm_medium=invite&referral_code=ANA42&gclid=x'), {
      'utm_source': 'whatsapp',
      'utm_medium': 'invite',
      'referral_code': 'ANA42',
    });
    expect(parseInstallReferrer('utm_source=google-play&utm_medium=organic'), {'utm_source': 'google-play', 'utm_medium': 'organic'});
    expect(parseInstallReferrer(''), isEmpty);
    expect(parseInstallReferrer('utm_source=landing&survero_web_id=0b9c7c2e-5d1a-4f7e-9a51-2a9f0f6b8c11'),
        {'utm_source': 'landing', 'survero_web_id': '0b9c7c2e-5d1a-4f7e-9a51-2a9f0f6b8c11'});
  });
}
