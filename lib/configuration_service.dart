import 'geolocation_service.dart';
import 'preferences.dart';

class ConfigurationService {
  static Future<void> applyUri(Uri uri) async {
    final url = (uri.scheme == 'http' || uri.scheme == 'https')
        ? '${uri.origin}${uri.path}'
        : uri.queryParameters['url'];
    await applyParameters(uri.queryParameters, url: url);
  }

  static Future<void> applyManagedConfig(Map<String, dynamic> config) async {
    await applyParameters(config, url: config[Preferences.url]?.toString());
  }

  /// SAIMOS CC setup deep link (`youmappics://setup`, see main.dart), e.g. from an invitation or
  /// account-activation page. Deliberately separate from [applyUri]/[applyParameters]: those treat
  /// any http(s) link's own origin as the new tracking server URL, which is right for the legacy
  /// org.traccar.client:// config-import feature but wrong here, where the Control Center URL/user
  /// are the link's own origin-independent payload. [trackingUrl] is optional and, unlike
  /// [applyUri]'s origin-based URL, only ever applied when the link explicitly carries it.
  static Future<void> applySaimosCcSetup({required String url, String? user, String? trackingUrl}) async {
    await Preferences.instance.setString(Preferences.saimosccUrl, url);
    if (user != null && user.isNotEmpty) {
      await Preferences.instance.setString(Preferences.saimosccUser, user);
    }
    if (trackingUrl != null && trackingUrl.isNotEmpty) {
      await Preferences.instance.setString(Preferences.url, trackingUrl);
      await GeolocationService.tracker.setConfig(Preferences.buildConfig());
    }
  }

  static Future<void> applyParameters(Map<String, dynamic> parameters, {String? url}) async {
    if (url != null) {
      await Preferences.instance.setString(Preferences.url, url);
    }
    await _applyStringParameter(parameters, Preferences.id);
    await _applyStringParameter(parameters, Preferences.accuracy);
    await _applyIntParameter(parameters, Preferences.distance);
    await _applyIntParameter(parameters, Preferences.interval);
    await _applyIntParameter(parameters, Preferences.angle);
    await _applyIntParameter(parameters, Preferences.heartbeat);
    await _applyBoolParameter(parameters, Preferences.buffer);
    await _applyBoolParameter(parameters, Preferences.wakelock);
    await _applyBoolParameter(parameters, Preferences.stopDetection);
    await _applyBoolParameter(parameters, Preferences.preferPlatformProviders);
    await GeolocationService.tracker.setConfig(Preferences.buildConfig());
  }

  static Future<void> _applyStringParameter(
      Map<String, dynamic> parameters, String key) async {
    final value = parameters[key];
    if (value != null) {
      await Preferences.instance.setString(key, value.toString());
    }
  }

  static Future<void> _applyIntParameter(
      Map<String, dynamic> parameters, String key) async {
    final raw = parameters[key];
    final value = raw is int ? raw : int.tryParse(raw?.toString() ?? '');
    if (value != null) {
      await Preferences.instance.setInt(key, value);
    }
  }

  static Future<void> _applyBoolParameter(
      Map<String, dynamic> parameters, String key) async {
    final raw = parameters[key];
    if (raw is bool) {
      await Preferences.instance.setBool(key, raw);
    } else if (raw is String) {
      switch (raw) {
        case 'false':
          await Preferences.instance.setBool(key, false);
        case 'true':
          await Preferences.instance.setBool(key, true);
      }
    }
  }
}
