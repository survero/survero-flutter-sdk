# Survero Flutter SDK

Product events, user identity and in-app surveys for Flutter.

- **Events:** `track`, `screen`, automatic `$install` / `$session_started` / `$session_ended`.
- **Identity:** a persistent device id, `identify(userId)` after login, `setTraits` for user properties.
- **Surveys:** a survey configured in the dashboard is shown as a bottom sheet and the answer is sent.

Everything is queued on disk when offline and retried. Nothing throws into your UI.

## Install

```yaml
dependencies:
  survero: ^0.5.0
```

Or let your agent do it: `npx survero init` in the app folder adds the package, writes `Survero.init` in
`lib/main.dart` and tells you the one manual step (the navigator key for surveys).

## Keys

Create a **public key** (`pk_live_…`) in the dashboard (Settings → API Keys) and use it in the app.
Public keys can only fetch surveys and send responses, so it is fine if someone extracts one from the app.

**Never ship a secret key (`sk_live_…`) in an app.** The API rejects them on SDK routes and `Survero.init`
prints a warning.

## `Survero.init` options

| Option | Default | |
|---|---|---|
| `apiKey` | — | Project **public** key (`pk_…`). |
| `appVersion` | — | Your app version (e.g. from `package_info_plus`): slice results by release. |
| `userId` | — | Same as calling `identify` right after init. |
| `locale` | system | The app's language if it is not the system one (same as `setLocale`). |
| `autocapture` | all on | Turn automatic events off: `{r'$screen': false}`. Wins over the project setting in the dashboard. |
| `excludeEmulators` | `true` | Emulators and simulators are marked as test devices and left out of the metrics. |
| `enableInDebug` | `false` | Debug builds send nothing unless `true`. To test without committing it: `enableInDebug: const bool.fromEnvironment('SURVERO_DEBUG')` and `flutter run --dart-define=SURVERO_DEBUG=true`. |
| `flushInterval` | 15 s | Events are batched; `await Survero.flush()` sends them now (useful in tests). |
| `baseUrl` | Survero cloud | Self-hosting or a staging API (`…/api/v1`). |

`init` never waits for the network (every request has a 10 s limit and is retried later), so awaiting it does not
hold your startup. Calls made before `init` finishes are kept (up to 100) and run when it is done.

Reserved prop keys are dropped with a warning (they are columns): `platform`, `app_version`, `sdk_version`,
`country`, `country_ip`, `locale`, `user_id`, `device_id`, `session_id`, `source`, `environment`, `event_id`,
`event_name`, `client_ts`, `server_ts`, `project_id`, `identity`.

## Usage

```dart
await Survero.init(
  apiKey: 'pk_live_xxxxxxxx',
  appVersion: '2.4.0', // stamped on every event and response
);

// Events: snake_case names (≤ 40 chars). Booleans are sent as 0/1.
Survero.track('story_completed', {'story_id': 'abc', 'duration': 42});
Survero.screen('paywall');

// After login / logout. Survero links the device to the user; events from before the login
// are attributed to the user too (nothing is rewritten).
Survero.identify('user-123');
Survero.setTraits({'plan': 'premium', 'motivation': 'travel'});
Survero.reset();

// Forward every event to another tool (e.g. Firebase Analytics):
Survero.addSink((event) => FirebaseAnalytics.instance.logEvent(name: event.name));

// The app has its own language picker: events and surveys follow it (remembered across launches).
Survero.setLocale('es'); // null = back to the system language

// Experiments: your app assigns the arm, Survero reads it. Safe to call every time (sent once per arm).
// Read any metric by arm with group_by "experiment.paywall_why".
Survero.exposure('paywall_why', 'why_screen');

// The team's phones, QA devices and store robots: out of every metric.
Survero.markInternal(); // or markInternal(reason: 'test' | 'bot')

// Privacy: the user declines analytics. Nothing more is recorded or sent; surveys are not shown.
Survero.optOut();
Survero.optIn();
```

### Automatic events

| Event | When | Turn off |
|---|---|---|
| `$install` | First open after install | `autocapture: {r'$install': false}` or the dashboard. Retention starts here. |
| `$session_started` | App opened after 30 min away | Same. Default retention activity. |
| `$session_ended` | Sent with the next session, with `duration_s` | Same. |
| `$screen` | Each `Survero.screen(name)` call | Same. |
| `$survey_gate_evaluated`, `$survey_shown`, `$survey_answered`, `$survey_dismissed` | Surveys | Always on (survey reading needs them). |
| `$experiment_exposure` | `Survero.exposure` | — |
| `$internal_device` | `Survero.markInternal`, or an emulator with `excludeEmulators` | — |
| `$install_referrer` | `Survero.setInstallReferrer` | — |

The project setting (dashboard → Settings → Automatic events) is read at app start and applies from the next launch.
Code in `init(autocapture:)` always wins.

### Install source (Android)

Survero invite links send the Play Store referrer (`utm_source`, `utm_medium`, `referral_code`). Read it with a plugin
such as [`play_install_referrer`](https://pub.dev/packages/play_install_referrer) and pass it on; the first one stays
as the person's `install_source`, `install_medium` and `install_code` traits:

```dart
final details = await PlayInstallReferrer.installReferrer;
await Survero.setInstallReferrer(details.installReferrer ?? '');
```

#### From your website to the app

If the visitor came from your site, build the store link with the web SDK (`Survero.storeUrl(...)`): on Android the
browser's anonymous id arrives inside the referrer above and the web visits and this install become one person
(web → app funnels). On iOS there is no install referrer; when the id reaches the app another way (a link, your
backend), pass it yourself:

```dart
await Survero.linkWebVisitor(webId);
```

In those funnels use an app-only step: `$install` also exists on the web (first visit).

### Local day

Every event carries the phone's UTC offset, so retention can be read by the user's own calendar day
(`day_basis: "local"`) instead of UTC.

## Surveys

Surveys are configured in the dashboard (type, question per language, trigger event, audience rules, caps). The SDK
paints the sheet: your app has no survey widget.

```dart
final navigatorKey = GlobalKey<NavigatorState>();
// MaterialApp(navigatorKey: navigatorKey, …)
Survero.surveys.attach(navigatorKey);

// Automatic: if a survey has trigger_event = story_completed and this user is eligible, it opens by itself.
Survero.track('story_completed');

// Manual, by slug. It goes through the same gate: audience rules, caps, already answered.
final outcome = await Survero.surveys.show('sean-ellis', context: context);
```

- **Types:** `single_choice`, `emoji`, `star`, `nps`, `free_text`. One sheet, one tap; an optional follow-up
  question appears in the same sheet.
- **Language:** the server sends the copy already in the device language (fallback: same language → project
  default → English → first available). Right-to-left languages are laid out RTL.
- **Caps:** at most one survey impression every 7 days per device, never again after answering or after two
  dismissals. The server applies its own caps and rules too.
- **Every evaluation is tracked** as `$survey_gate_evaluated` with a `reason` (`shown`, `not_eligible`,
  `cooldown`, `answered`, `dismissed_max`, `no_context`, `offline`…), so "why didn't the survey show?" has an answer.
  Also `$survey_shown`, `$survey_answered`, `$survey_dismissed`.
- **Style:** server style (dashboard) → `Survero.surveys.theme(SurveroTheme(...))` → your app theme
  (light/dark, typography).
  The primary color paints the selected answer and the buttons; the rest of the sheet follows the app theme.
- **Navigation:** the sheet is a route on the attached navigator. Track the trigger event after your own navigation
  settles (e.g. after `Navigator.pop`): a `pop` that runs once the sheet is open closes the sheet, not your screen.
- **Your own UI (headless):** `Survero.surveys.renderer((context, survey) async => SurveyOutcome.answered(...))`.
  The SDK still records impressions, caps and events.
- **Kill switch:** `Survero.surveys.enabled(false)`.

`Survero.show(context:, surveyId:)` (star surveys by id) still works for apps on 0.1–0.3 and is deprecated.

The SDK never throws into your UI: if the survey can't be loaded or sent, it logs with `debugPrint` and returns.

### Already have an analytics service?

Plug Survero into it instead of changing every call:

```dart
const survero = SurveroSink(deny: {'debug_tap'});

void log(String name, Map<String, Object?> params) {
  firebase.logEvent(name: name, parameters: params);
  survero.log(name, params);
}
```

### Debug builds

In debug builds events are **not sent** (only logged and passed to sinks) so QA reinstalls don't pollute your
data. Use `Survero.init(..., enableInDebug: true)` to send them. Surveys always work.

### Sessions

A session ends after 30 minutes without activity. `$session_ended` (with `duration_s`) is sent when the next
session starts, because mobile apps can't reliably report when they are killed.

## Local development

Point the SDK at a local API with `baseUrl: 'http://localhost:4000/api/v1'` (Android emulator:
`http://10.0.2.2:4000/api/v1`). See `example/`.
