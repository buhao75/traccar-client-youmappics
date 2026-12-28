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
import 'managed_config_service.dart';
import 'map_screen.dart';
import 'password_service.dart';
import 'preferences.dart';

final mapScreenKey = GlobalKey<MapScreenState>();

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
