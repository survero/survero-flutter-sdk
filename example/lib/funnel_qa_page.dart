import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:survero/survero.dart';

/// Pasos del embudo de QA: onboarding → paywall → compra.
const funnelSteps = ['onboarding_started', 'onboarding_completed', 'paywall_shown', 'purchase_completed'];

/// Canales de adquisición simulados (trait `channel`), para segmentar el embudo por canal.
const channels = ['organic', 'instagram_ads', 'google_ads'];

/// Página de QA para probar embudos: un usuario a mano o N usuarios simulados.
///
/// Cada usuario simulado es una instalación nueva: se borra el `device_id` guardado y se vuelve a llamar a
/// [Survero.init], que emite `$install` y `$session_started` como en un dispositivo real. Solo para QA.
class FunnelQaPage extends StatelessWidget {
  const FunnelQaPage({super.key, required this.reinit});

  /// Vuelve a inicializar el SDK (y a conectar el navigator de encuestas).
  final Future<void> Function() reinit;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Funnel QA')),
      body: ListView(
        padding: const EdgeInsets.all(24),
        children: [
          Text('Un usuario', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          for (final step in funnelSteps)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: OutlinedButton(
                onPressed: () async {
                  await Survero.track(step, _propsFor(step, 0));
                  await Survero.flush();
                  if (context.mounted) _snack(context, 'track("$step")');
                },
                child: Text('track("$step")'),
              ),
            ),
          const Divider(height: 32),
          Text('Usuarios simulados', style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          const Text(
            '20 instalaciones nuevas repartidas en 3 canales. Llegan al paso 1: 20, paso 2: 14, '
            'paso 3: 9, paso 4: 4 (con abandono distinto por canal).',
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () async {
              final messenger = ScaffoldMessenger.of(context);
              final n = await simulateUsers(reinit: reinit);
              messenger.showSnackBar(SnackBar(content: Text('$n usuarios simulados enviados')));
            },
            child: const Text('Simular 20 usuarios'),
          ),
        ],
      ),
    );
  }

  static void _snack(BuildContext context, String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 1)));
}

/// Hasta qué paso llega el usuario `i` (1 = solo el primero … 4 = compra). Determinista para poder comprobarlo.
int reachedSteps(int i) {
  if (i < 4) return 4; // 4 compran
  if (i < 9) return 3; // 5 ven el paywall y no compran
  if (i < 14) return 2; // 5 terminan el onboarding y no ven el paywall
  return 1; // 6 empiezan el onboarding y lo dejan
}

Map<String, Object?>? _propsFor(String step, int i) => switch (step) {
      'onboarding_started' => {'variant': i.isEven ? 'a' : 'b'},
      'paywall_shown' => {'placement': 'onboarding_end'},
      'purchase_completed' => {'plan': i.isEven ? 'annual' : 'monthly', 'price': i.isEven ? 59.99 : 7.99, 'currency': 'USD'},
      _ => null,
    };

/// Envía [count] usuarios simulados y devuelve cuántos mandó.
Future<int> simulateUsers({required Future<void> Function() reinit, int count = 20}) async {
  final prefs = await SharedPreferences.getInstance();
  for (var i = 0; i < count; i++) {
    // Instalación nueva: sin device_id guardado, init crea uno y emite $install.
    await prefs.remove('survero_device_id');
    await reinit();
    await Survero.identify('qa-funnel-${i.toString().padLeft(2, '0')}');
    await Survero.setTraits({'channel': channels[i % channels.length]});
    for (final step in funnelSteps.take(reachedSteps(i))) {
      await Survero.screen(step.split('_').first);
      await Survero.track(step, _propsFor(step, i));
    }
    await Survero.flush();
  }
  // Se deja una instalación limpia para seguir probando a mano.
  await prefs.remove('survero_device_id');
  await reinit();
  return count;
}
