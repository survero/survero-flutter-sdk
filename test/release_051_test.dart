import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:survero/src/core/survero.dart';
import 'package:survero/src/core/survero_client.dart';

/// 0.5.1: PROD-037 (tope de tiempo, init sin esperas de red) y PROD-038 (llamadas antes del init).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<http.Request> requests;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    requests = [];
  });
  tearDown(() {
    Survero.dispose();
    Survero.debugHttpClient = null;
  });

  List<String> eventNames() => [
        for (final r in requests.where((r) => r.url.path.endsWith('/sdk/events')))
          for (final e in (jsonDecode(r.body)['events'] as List)) e['event_name'] as String,
      ];

  test('PROD-038: lo llamado antes de init se envía al terminar, en orden', () async {
    Survero.debugHttpClient = MockClient((r) async {
      requests.add(r);
      return http.Response('{}', 202);
    });
    unawaited(Survero.track('early_one'));
    unawaited(Survero.identify('user-1'));
    unawaited(Survero.track('early_two', {'n': 2}));
    await Survero.init(apiKey: 'pk_live_test', baseUrl: 'https://api.test/api/v1', enableInDebug: true);
    await Survero.flush();
    final names = eventNames();
    expect(names, containsAllInOrder(['early_one', 'early_two']));
    expect(requests.where((r) => r.url.path.endsWith('/sdk/identify')).single.body, contains('user-1'));
    final two = [
      for (final r in requests.where((r) => r.url.path.endsWith('/sdk/events')))
        for (final e in (jsonDecode(r.body)['events'] as List)) if (e['event_name'] == 'early_two') e,
    ].single;
    expect(two['user_id'], 'user-1');
  });

  test('PROD-037: init con userId no espera a una red colgada', () async {
    final hang = Completer<http.Response>();
    Survero.debugHttpClient = MockClient((r) {
      requests.add(r);
      return hang.future;
    });
    await Survero.init(apiKey: 'pk_live_test', baseUrl: 'https://api.test/api/v1', userId: 'user-1', enableInDebug: true)
        .timeout(const Duration(seconds: 3));
    expect(Survero.isInitialized, isTrue);
  });

  test('PROD-037: una petición colgada se corta y queda para reintentar', () async {
    final client = SurveroClient(
      apiKey: 'pk_live_test',
      baseUrl: 'https://api.test/api/v1',
      httpClient: MockClient((_) => Completer<http.Response>().future),
      timeout: const Duration(milliseconds: 50),
    );
    final started = DateTime.now();
    expect(await client.postEvents([{'event_name': 'x'}]), SendOutcome.retry);
    expect(DateTime.now().difference(started), lessThan(const Duration(seconds: 2)));
    expect(await client.eligible({'device_id': 'd'}), isNull);
  });
}
