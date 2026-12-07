import 'dart:convert';

/// An event as the SDK records it (and as the [Survero.addSink] sinks receive it).
class SurveroEvent {
  final String eventId;
  final String name;
  final Map<String, Object?> props;
  final DateTime clientTs;
  final String deviceId;
  final String? userId;
  final String? sessionId;

  /// The phone's UTC offset when the event happened, in minutes (for retention by the user's local day).
  final int? tzOffsetMin;

  const SurveroEvent({
    required this.eventId,
    required this.name,
    required this.props,
    required this.clientTs,
    required this.deviceId,
    this.userId,
    this.sessionId,
    this.tzOffsetMin,
  });

  /// Body of one `POST /sdk/events` event, with the device context stamped as columns.
  Map<String, Object?> toJson(EventContext context) => {
        'event_id': eventId,
        'event_name': name,
        'device_id': deviceId,
        'user_id': ?userId,
        'session_id': ?sessionId,
        'props': props,
        'client_ts': clientTs.toUtc().toIso8601String(),
        'tz_offset_min': ?tzOffsetMin,
        'app_version': ?context.appVersion,
        'platform': context.platform,
        'sdk_version': context.sdkVersion,
        'country': ?context.country,
        'locale': ?context.locale,
      };

  Map<String, Object?> toStorage() => {
        'event_id': eventId,
        'event_name': name,
        'props': props,
        'client_ts': clientTs.toUtc().toIso8601String(),
        'device_id': deviceId,
        'user_id': ?userId,
        'session_id': ?sessionId,
        'tz_offset_min': ?tzOffsetMin,
      };

  factory SurveroEvent.fromStorage(Map<String, Object?> json) => SurveroEvent(
        eventId: json['event_id'] as String,
        name: json['event_name'] as String,
        props: Map<String, Object?>.from(json['props'] as Map? ?? const {}),
        clientTs: DateTime.parse(json['client_ts'] as String),
        deviceId: json['device_id'] as String,
        userId: json['user_id'] as String?,
        sessionId: json['session_id'] as String?,
        tzOffsetMin: (json['tz_offset_min'] as num?)?.toInt(),
      );

  @override
  String toString() => 'SurveroEvent($name ${jsonEncode(props)})';
}

/// Breakdown dimensions the SDK stamps on every event (columns on the server, never props).
class EventContext {
  final String platform;
  final String sdkVersion;
  final String? appVersion;
  final String? locale;
  final String? country;

  const EventContext({
    required this.platform,
    required this.sdkVersion,
    this.appVersion,
    this.locale,
    this.country,
  });

  /// Same context with another language (Survero.setLocale). The country stays the system one unless the new
  /// locale carries a region (`es-MX`).
  EventContext withLocale(String? locale, {required String? systemLocale}) {
    final effective = locale ?? systemLocale;
    return EventContext(
      platform: platform,
      sdkVersion: sdkVersion,
      appVersion: appVersion,
      locale: effective,
      country: countryFromLocale(locale) ?? countryFromLocale(systemLocale),
    );
  }

  /// `es_CO` / `es-CO` → country `CO`. It is the locale's region, not IP geolocation.
  static String? countryFromLocale(String? locale) {
    if (locale == null) return null;
    final parts = locale.split(RegExp('[_-]'));
    for (final part in parts.skip(1)) {
      if (RegExp(r'^[A-Za-z]{2}$').hasMatch(part)) return part.toUpperCase();
    }
    return null;
  }
}
