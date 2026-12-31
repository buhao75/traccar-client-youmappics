import 'dart:async';
import 'dart:ui' show PlatformDispatcher;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:app_links/app_links.dart';
import 'package:rate_my_app/rate_my_app.dart';
import 'package:traccar_client/push_service.dart';
import 'package:traccar_client/quick_actions.dart';

import 'app_keys.dart';
import 'configuration_service.dart';
import 'geolocation_service.dart';
import 'l10n/app_localizations.dart';
import 'main_screen.dart';
import 'managed_config_service.dart';
import 'map_screen.dart';
import 'password_service.dart';
import 'preferences.dart';
import 'settings_screen.dart';

final mapScreenKey = GlobalKey<MapScreenState>();
final mainScreenKey = GlobalKey<MainScreenState>();
final settingsScreenKey = GlobalKey<SettingsScreenState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Firebase.initializeApp();
  FlutterError.onError = FirebaseCrashlytics.instance.recordFlutterFatalError;
  PlatformDispatcher.instance.onError = (error, stack) {
    FirebaseCrashlytics.instance.recordError(error, stack, fatal: true);
    return true;
  };
  await Preferences.init();
  await GeolocationService.tracker.init(Preferences.buildConfig());
  await PushService.init();
  await ManagedConfigService.init();
  runApp(const MainApp());
}

class MainApp extends StatefulWidget {
  const MainApp({super.key});

  @override
  State<MainApp> createState() => _MainAppState();
}

class _MainAppState extends State<MainApp> {
  RateMyApp rateMyApp = RateMyApp(minDays: 0, minLaunches: 0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _initLinks();
      await rateMyApp.init();
      final dialogContext = navigatorKey.currentContext;
      if (dialogContext != null && dialogContext.mounted && rateMyApp.shouldOpenDialog) {
        await rateMyApp.showRateDialog(dialogContext);
      }
    });
  }

  Future<void> _initLinks() async {
    final appLinks = AppLinks();
    final initialUri = await appLinks.getInitialLink();
    if (initialUri != null) {
      await _handleUri(initialUri);
    }
    appLinks.uriLinkStream.listen(_handleUri);
  }

  Future<void> _handleUri(Uri uri) async {
    final context = navigatorKey.currentState?.overlay?.context;
    if (Preferences.instance.getString(Preferences.password) != null) {
      if (context == null || !context.mounted) return;
      if (!await PasswordService.authenticate(context) || !context.mounted) return;
    }
    if (uri.host == 'action') {
      try {
        switch (uri.pathSegments.firstOrNull) {
          case 'start':
            await GeolocationService.tracker.start();
          case 'stop':
            await GeolocationService.tracker.stop();
        }
      } on PlatformException {
        // permission denied or startup error
      }
      return;
    }
    // Event mail links: youmappics://event?host=<host>&target=view|edit&extent=<minx>,<miny>,<maxx>,<maxy>
    // or https://<host>/cc-com/event#target=...&extent=... (params in the
    // fragment there, so locations don't end up in access logs). "target" is
    // only meaningful for the desktop viewer link; the app zooms to the
    // extent in its own configured map either way.
    if ((uri.scheme == 'youmappics' && uri.host == 'event') ||
        ((uri.scheme == 'http' || uri.scheme == 'https') && uri.path == '/cc-com/event')) {
      _handleEventLink(uri);
      return;
    }
    // SAIMOS CC setup links: youmappics://setup?saimoscc_url=<url>&saimoscc_user=<user>&url=<tracking url>,
    // or https://<host>/cc-com/setup#saimoscc_url=...&saimoscc_user=...&url=... (params in the fragment,
    // like the event link above, so they don't end up in access logs). Lets an invitation or
    // account-activation page pre-fill the Control Center server/username instead of making the
    // user type the URL into Settings themselves. The tracking server URL (the same key/semantics
    // as org.traccar.client://'s own "url" param) is optional and only applied when present -- most
    // setup links only need to set the Control Center server. Handled before the generic
    // config-import dialog below on purpose: that dialog is for org.traccar.client:// links, a
    // scheme shared with upstream Traccar Client, where applying the link would also silently
    // overwrite the tracking server URL from the link's own origin -- wrong for this case.
    if ((uri.scheme == 'youmappics' && uri.host == 'setup') ||
        ((uri.scheme == 'http' || uri.scheme == 'https') && uri.path == '/cc-com/setup')) {
      await _handleSetupLink(uri, context);
      return;
    }
    if (context == null || !context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(AppLocalizations.of(context)!.configurationMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(AppLocalizations.of(context)!.cancelButton),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(AppLocalizations.of(context)!.okButton),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await ConfigurationService.applyUri(uri);
      mapScreenKey.currentState?.refresh();
    }
  }

  // Strips an explicit default HTTPS port (":443"), matching how
  // JavaScript's location.host (used server-side to build the "host" param)
  // omits it, so a configured CC URL with an explicit ":443" still compares
  // equal to a link's host.
  String _stripDefaultPort(String authority) =>
      authority.endsWith(':443') ? authority.substring(0, authority.length - 4) : authority;

  // Only ever zooms within the app's own configured MapStore context -- a
  // link whose host doesn't match the configured CC server is ignored rather
  // than passed to the signed-in WebView.
  void _handleEventLink(Uri uri) {
    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    final configuredAuthority = _stripDefaultPort(Uri.tryParse(ccUrl)?.authority ?? '');
    if (configuredAuthority.isEmpty) return;

    final Map<String, String> params;
    final String linkAuthority;
    if (uri.scheme == 'youmappics') {
      params = uri.queryParameters;
      linkAuthority = _stripDefaultPort(params['host'] ?? '');
    } else {
      params = Uri.splitQueryString(uri.fragment);
      linkAuthority = _stripDefaultPort(uri.authority);
    }
    if (linkAuthority != configuredAuthority) return;

    final extent = (params['extent'] ?? '').split(',').map(double.tryParse).toList();
    if (extent.length != 4 || extent.any((v) => v == null)) return;
    mapScreenKey.currentState?.openEvent(extent: extent.cast<double>());
  }

  // Unlike the event link above, there's no existing configured CC URL to check the link against
  // here -- that's the whole point, it's how the URL gets configured in the first place. So this
  // asks for confirmation instead, showing the URL the link wants to set, the same way the
  // org.traccar.client:// config-import dialog already does for tracking config.
  Future<void> _handleSetupLink(Uri uri, BuildContext? context) async {
    final params = uri.scheme == 'youmappics' ? uri.queryParameters : Uri.splitQueryString(uri.fragment);
    final ccUrl = params[Preferences.saimosccUrl];
    if (ccUrl == null || !ccUrl.startsWith('https://')) return;
    final ccUser = params[Preferences.saimosccUser];
    final trackingUrl = params[Preferences.url];
    if (trackingUrl != null && !trackingUrl.startsWith('https://')) return;

    if (context == null || !context.mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        content: Text(trackingUrl == null
            ? AppLocalizations.of(context)!.saimosccSetupMessage(ccUrl)
            : AppLocalizations.of(context)!.saimosccSetupMessageWithTrackingUrl(ccUrl, trackingUrl)),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(AppLocalizations.of(context)!.cancelButton),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(AppLocalizations.of(context)!.okButton),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await ConfigurationService.applySaimosCcSetup(url: ccUrl, user: ccUser, trackingUrl: trackingUrl);
    mapScreenKey.currentState?.refresh();
    // MapScreen is always in the widget tree, but MainScreen/SettingsScreen only refresh
    // themselves this way if one of them happens to be the one currently on top -- e.g. the app
    // was backgrounded on Settings when the link was tapped from an email/browser.
    mainScreenKey.currentState?.refresh();
    settingsScreenKey.currentState?.refresh();
  }

  @override
  Widget build(BuildContext context) {
    const seedColor = Color(0xFF385632);
    final lightScheme = ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.light);
    final darkScheme = ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.dark);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: messengerKey,
      navigatorKey: navigatorKey,
      localizationsDelegates: [
        ...AppLocalizations.localizationsDelegates,
        GlobalMaterialLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      theme: ThemeData(
        colorScheme: lightScheme,
        appBarTheme: const AppBarTheme(
          backgroundColor: seedColor,
          foregroundColor: Colors.white,
        ),
      ),
      darkTheme: ThemeData(
        colorScheme: darkScheme,
        appBarTheme: const AppBarTheme(
          backgroundColor: seedColor,
          foregroundColor: Colors.white,
        ),
      ),
      builder: (context, child) {
        // ignore: deprecated_member_use
        return MaterialUiCompatibilityBridge(child: child!);
      },
      home: Stack(
        children: [
          const QuickActionsInitializer(),
          MapScreen(key: mapScreenKey),
        ],
      ),
    );
  }
}
