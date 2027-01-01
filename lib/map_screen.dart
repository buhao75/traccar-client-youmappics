import 'dart:convert';
import 'dart:io';

import 'package:firebase_crashlytics/firebase_crashlytics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';
import 'package:xml/xml.dart';

import 'create_event.dart';
import 'l10n/app_localizations.dart';
import 'main.dart' show mainScreenKey;
import 'main_screen.dart';
import 'preferences.dart';

enum _Status { loading, error, ready }

class MapScreen extends StatefulWidget {
  const MapScreen({super.key});

  @override
  State<MapScreen> createState() => MapScreenState();
}

class MapScreenState extends State<MapScreen> {
  _Status _status = _Status.loading;
  String _errorMessage = '';
  bool _errorNeedsSettings = false;
  late WebViewController _controller;
  String _localStorageJs = '';
  bool _didInitialSecurityReload = false;
  List<double>? _pendingEventExtent;

  Map<String, dynamic> _tokens = {};
  String _userDetailsXml = '';
  List<String> _registerServiceList = [
    'saimosws/services/manage_tracking_deviceid',
    'saimosws/services/manage_guardtracker_device',
  ];
  int _serviceIndex = 0;
  bool _triedDbCommunicatorRegistration = false;
  List<String> _stayInWords = ['/saimoscc/', '/saimosws/', '/mapstore/', '/ms/', '/cc-com/'];
  int _slowChunkLoadRetries = 0;

  // MapStore lazy-loads its UI code as separate dist/*.chunk.js bundles after
  // the initial page finishes -- if the CC server is slow/overloaded serving
  // those, MapStore falls back to its own generic "resource not found" +
  // login screen with no indication anything actually went wrong. Checked
  // once per page load, well after the chunks would normally have arrived.
  static const _slowChunkLoadWatchdogJs = '''
    setTimeout(() => {
      try {
        const stuck = performance.getEntriesByType('resource')
          .some(r => r.name.includes('/dist/') && r.name.endsWith('.chunk.js') && r.responseEnd === 0);
        if (stuck && window.FlutterSlowLoad) {
          window.FlutterSlowLoad.postMessage('stuck');
        }
      } catch (e) {}
    }, 15000);
  ''';

  @override
  void initState() {
    super.initState();
    _setup();
  }

  Future<void> _setup() async {
    await Permission.locationWhenInUse.request();
    _controller = WebViewController();
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.setBackgroundColor(Colors.white);
    await _controller.addJavaScriptChannel('FlutterSlowLoad', onMessageReceived: (_) => _handleSlowChunkLoad());

    // WebViews don't show JS alert()/confirm() dialogs unless the host app
    // renders them itself; without this, MapStore's delete confirmation
    // (window.confirm()) never appears on either platform.
    await _controller.setOnJavaScriptAlertDialog((request) async {
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(request.message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(AppLocalizations.of(ctx)!.okButton),
            ),
          ],
        ),
      );
    });
    await _controller.setOnJavaScriptConfirmDialog((request) async {
      if (!mounted) return false;
      final result = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          content: Text(request.message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(AppLocalizations.of(ctx)!.cancelButton),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(AppLocalizations.of(ctx)!.okButton),
            ),
          ],
        ),
      );
      return result ?? false;
    });

    final navDelegate = NavigationDelegate(
      onNavigationRequest: (req) {
        if (!req.isMainFrame) return NavigationDecision.navigate;
        if (_stayInWords.any(req.url.contains)) return NavigationDecision.navigate;
        launchUrl(Uri.parse(req.url), mode: LaunchMode.externalApplication);
        return NavigationDecision.prevent;
      },
      onPageStarted: (_) {
        if (_localStorageJs.isNotEmpty) {
          _controller.runJavaScript(_localStorageJs).catchError(_recordJsEvalError);
        }
        _controller.runJavaScript(_slowChunkLoadWatchdogJs).catchError(_recordJsEvalError);
      },
      onPageFinished: (_) {
        // On a freshly created WebView, this first-ever page load can race
        // MapStore's own boot JS against the onPageStarted injection above,
        // so it renders its login mask despite valid credentials having been
        // set. A one-time reload after that first load finishes guarantees
        // the second load sees the already-persisted localStorage value
        // before MapStore's JS runs at all. Warm reloads (via the app's
        // refresh button) never hit this, so the flag is never reset.
        if (_localStorageJs.isNotEmpty && !_didInitialSecurityReload) {
          _didInitialSecurityReload = true;
          _controller.reload();
          return;
        }
        _applyPendingEventZoom();
      },
      onWebResourceError: (error) {
        // iOS reclaims a backgrounded WebView's content process under memory
        // pressure, which otherwise leaves the page blank/stale with no
        // visible error. This is an expected, self-recovering condition, not
        // a user-facing error, so there's no snackbar -- just take the
        // recovery reload under our own control (instead of leaving it to
        // WebKit) and record it as a non-fatal in Crashlytics (log() alone is
        // never uploaded without an accompanying crash/non-fatal/ANR) so we
        // can confirm whether this is really the cause behind field reports
        // of the map "reloading itself" after the app was backgrounded.
        if (error.errorType == WebResourceErrorType.webContentProcessTerminated) {
          _recordNonFatal(
            Exception('WebView content process terminated'),
            null,
            reason: 'webview_content_process_terminated',
          );
          _controller.reload();
        }
      },
    );

    if (Platform.isIOS) {
      // WKWebView's default user agent omits the "Mobile/... Safari/..." tokens
      // that real Safari adds, so MapStore's browser-sniffing rejects it as
      // unsupported. Report a real mobile Safari user agent instead.
      await _controller.setUserAgent(
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 '
        '(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1',
      );
      // Without this, iOS's WebView cancels loading on a self-signed certificate
      // (e.g. an internal Control Center server). This is the officially
      // supported equivalent of the Android setOnSSlAuthError call below --
      // supersedes the old WebViewSSLBypass.swift native swizzle, which broke
      // silently across plugin versions (see CLAUDE.md for that history).
      await (navDelegate.platform as WebKitNavigationDelegate).setOnSSlAuthError((error) {
        error.proceed();
      });
    }

    if (Platform.isAndroid) {
      final ac = _controller.platform as AndroidWebViewController;
      await ac.setGeolocationPermissionsPromptCallbacks(
        onShowPrompt: (_) async =>
            GeolocationPermissionsResponse(allow: true, retain: false),
      );
      // Without this, Android's WebView cancels loading on a self-signed
      // certificate (e.g. an internal Control Center server) -- see the
      // matching iOS setOnSSlAuthError call above.
      await (navDelegate.platform as AndroidNavigationDelegate).setOnSSlAuthError((error) {
        error.proceed();
      });
      await ac.setOnShowFileSelector((params) async {
        const ch = MethodChannel('org.traccar.client/file_picker');
        final uris = await ch.invokeListMethod<String>('pickFiles', {
          'mimeTypes': params.acceptTypes.where((t) => t.isNotEmpty).toList(),
          'allowMultiple': params.mode == FileSelectorMode.openMultiple,
        });
        return uris ?? [];
      });
    }

    await _controller.setNavigationDelegate(navDelegate);
    _startFlow();
  }

  // Without an explicit timeout Dart's HttpClient has none and would hang
  // until the OS-level TCP timeout, which can take minutes and would leave
  // the loading spinner stuck with no feedback. connectionTimeout alone only
  // bounds the TCP handshake, not the time spent waiting for the server to
  // actually respond, so every req.close()/response-body join() below is
  // separately wrapped in .timeout(_networkTimeout) too.
  static const _networkTimeout = Duration(seconds: 15);

  HttpClient _httpClient() => HttpClient()
    ..connectionTimeout = _networkTimeout
    ..badCertificateCallback = (cert, host, port) => true;

  // Extracts scheme + host + port (no trailing slash)
  String _origin(String url) {
    final uri = Uri.parse(url.split('#')[0]);
    return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';
  }

  // Returns ccUrl with trailing slash (preserving path), used for GeoStore endpoints
  String _ccBase(String url) {
    final s = url.split('#')[0];
    return s.endsWith('/') ? s : '$s/';
  }

  Future<void> _startFlow() async {
    final traccarUrl = Preferences.instance.getString(Preferences.url) ?? '';

    // Fetch app service info from tracking server (non-fatal). Uses a
    // platform-neutral filename, separate from the old native Android app's
    // "youmappics-android.json" (which is still served as-is for that
    // app's still-active installs and must not be renamed/removed).
    if (traccarUrl.isNotEmpty) {
      try {
        final infoUrl = '${_origin(traccarUrl)}/appupdates/youmappics.json';
        final req = await _httpClient().getUrl(Uri.parse(infoUrl));
        final res = await req.close().timeout(_networkTimeout);
        if (res.statusCode == 200) {
          final body = await res.transform(utf8.decoder).join().timeout(_networkTimeout);
          final json = jsonDecode(body) as Map<String, dynamic>;
          if (json['tosregisterdeviceservicelist'] is List) {
            _registerServiceList =
                List<String>.from(json['tosregisterdeviceservicelist'] as List);
          }
          if (json['stayinwebviewurlwords'] is List) {
            _stayInWords =
                List<String>.from(json['stayinwebviewurlwords'] as List);
          }
        }
      } catch (_) {}
    }

    await _authenticateGeoStore();
  }

  Future<void> _authenticateGeoStore() async {
    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    final user = Preferences.instance.getString(Preferences.saimosccUser) ?? '';
    final pass = Preferences.instance.getString(Preferences.saimosccPassword) ?? '';

    final l10n = AppLocalizations.of(context)!;

    if (!ccUrl.startsWith('https://')) {
      _showError(l10n.ccUrlRequiredError, needsSettings: true);
      return;
    }
    if (user.isEmpty || pass.isEmpty) {
      _showError(l10n.ccCredentialsRequiredError, needsSettings: true);
      return;
    }

    final loginUrl = '${_ccBase(ccUrl)}rest/geostore/session/login';
    final credentials = base64Encode(utf8.encode('$user:$pass'));

    try {
      final req = await _httpClient().postUrl(Uri.parse(loginUrl));
      req.headers
        ..set('Authorization', 'Basic $credentials')
        ..set('content-type', 'application/json')
        ..set('cache-control', 'no-cache');
      final res = await req.close().timeout(_networkTimeout);

      if (res.statusCode == 200) {
        var body = await res.transform(utf8.decoder).join().timeout(_networkTimeout);
        // Older GeoStore wraps the token: {"sessionToken":{...,"token_type":"bearer"}}
        body = body
            .replaceFirst('{"sessionToken":', '')
            .replaceAll(RegExp(r',"token_type":"bearer"\}\}$'), ',"token_type":"bearer"}');
        _tokens = jsonDecode(body) as Map<String, dynamic>;
        _serviceIndex = 0;
        await _registerDevice();
      } else if (res.statusCode == 401) {
        _showError(l10n.ccAuthError401);
      } else {
        _showError(l10n.ccAuthErrorStatus(res.statusCode));
      }
    } on SocketException catch (_) {
      _showError(l10n.ccConnectionTimeoutError(ccUrl));
    } catch (e) {
      _showError(l10n.ccConnectionError(e.toString()));
    }
  }

  // SAIMOS CC's clean cc-db-communicator endpoint, replacing the old Talend
  // job (manage_tracking_deviceid) there. This backend doesn't run
  // cc-db-communicator, so this always 404s and falls through to the legacy
  // GET-based fallback list below (harmless, tried once per app start).
  Future<bool> _registerDeviceViaDbCommunicator() async {
    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    final deviceId = Preferences.instance.getString(Preferences.id) ?? '';
    final username = Preferences.instance.getString(Preferences.saimosccUser) ?? '';
    final token = _tokens['access_token']?.toString() ?? '';
    final url = '${_origin(ccUrl)}/cc-com/api/v1/tracking/registerDevice';

    try {
      final req = await _httpClient().postUrl(Uri.parse(url));
      req.headers.set('content-type', 'application/json');
      req.write(jsonEncode({
        'deviceId': deviceId,
        'username': username,
        'authKey': token,
      }));
      final res = await req.close().timeout(_networkTimeout);
      await res.transform(utf8.decoder).join().timeout(_networkTimeout);
      return res.statusCode == 200;
    } catch (_) {
      return false;
    }
  }

  Future<void> _registerDevice() async {
    final l10n = AppLocalizations.of(context)!;

    if (!_triedDbCommunicatorRegistration) {
      _triedDbCommunicatorRegistration = true;
      if (await _registerDeviceViaDbCommunicator()) {
        await _getUserDetails();
        return;
      }
    }

    if (_serviceIndex >= _registerServiceList.length) {
      // All services exhausted – continue to user details anyway
      _serviceIndex = 0;
      await _getUserDetails();
      return;
    }

    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    final deviceId = Preferences.instance.getString(Preferences.id) ?? '';
    final username = Preferences.instance.getString(Preferences.saimosccUser) ?? '';
    final token = _tokens['access_token']?.toString() ?? '';
    // Fallback list has no leading slash, but the live JSON from
    // appupdates/youmappics.json does (e.g. "/saimosws/services/..."),
    // which would otherwise produce a double slash below.
    final service =
        _registerServiceList[_serviceIndex].replaceFirst(RegExp(r'^/+'), '');

    final serviceUrl = '${_origin(ccUrl)}/$service'
        '?method=runJob'
        '&arg1=--context_param%20deviceid=${Uri.encodeComponent(deviceId)}'
        '&arg3=--context_param%20username=${Uri.encodeComponent(username)}'
        '&arg11=--context_param%20authkey=${Uri.encodeComponent(token)}';

    try {
      final req = await _httpClient().getUrl(Uri.parse(serviceUrl));
      final res = await req.close().timeout(_networkTimeout);
      if (res.statusCode != 200) {
        _serviceIndex++;
        await _registerDevice();
        return;
      }
      // Parse job status – show snackbar on FAILED, but continue regardless
      final body = await res.transform(utf8.decoder).join().timeout(_networkTimeout);
      if (body.contains('jobstatus') && body.contains('FAILED')) {
        _showSnackbar(l10n.ccRegistrationFailed);
      }
      _serviceIndex = 0;
    } catch (_) {
      _serviceIndex++;
      await _registerDevice();
      return;
    }

    await _getUserDetails();
  }

  Future<void> _getUserDetails() async {
    final l10n = AppLocalizations.of(context)!;
    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    final token = _tokens['access_token']?.toString() ?? '';
    final detailsUrl =
        '${_ccBase(ccUrl)}rest/geostore/users/user/details?includeattributes=true';

    try {
      final req = await _httpClient().getUrl(Uri.parse(detailsUrl));
      req.headers.set('Authorization', 'Bearer $token');
      final res = await req.close().timeout(_networkTimeout);
      if (res.statusCode == 200) {
        _userDetailsXml = await res.transform(utf8.decoder).join().timeout(_networkTimeout);
        _buildAndLoadMap();
      } else {
        _showError(l10n.ccUserDetailError(res.statusCode));
      }
    } on SocketException catch (_) {
      _showError(l10n.ccConnectionTimeoutError(ccUrl));
    } catch (e) {
      _showError(l10n.ccGeoStoreError(e.toString()));
    }
  }

  // MapStore's persisted-security localStorage key is namespaced per app
  // instance using the last path segment of the CC base URL (e.g. "saimoscc"
  // for .../saimoscc/#/...) -- confirmed by inspecting a real logged-in
  // session's localStorage, which used "saimoscc:mapstore.persistence.security".
  // Derived from the URL instead of hardcoded in case a deployment ever uses
  // a different app mount path.
  String _ccAppName(String url) {
    final segments = Uri.parse(_ccBase(url)).pathSegments.where((s) => s.isNotEmpty);
    return segments.isNotEmpty ? segments.last : 'saimoscc';
  }

  void _buildAndLoadMap() {
    try {
      final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
      final userJson = _parseUserXml(_userDetailsXml);
      // Current MapStore (verified by inspecting a real interactive login's
      // localStorage) persists the session under
      // "<app-name>:mapstore.persistence.security" with this shape. Some CC
      // deployments may still run an older MapStore version that instead
      // reads the legacy "mapstore2.persist.security" key/shape (authHeader/
      // errorCause/password* fields) -- confirmed on this fork's own CC
      // server (wildkogel.steigemann.de), which still uses the legacy
      // key/shape while SAIMOS Guard's test backend uses the new one. Since
      // we can't detect which a given server expects from here, write BOTH.
      final currentSecurity = jsonEncode({
        'user': userJson,
        'rules': [],
        'loading': false,
        'error': null,
        'lastRefresh': null,
        'previousRules': [],
        'token': _tokens['access_token'],
        'refresh_token': _tokens['refresh_token'],
        'expires': _tokens['expires'],
        'loginError': null,
        'showModalSecurityPopup': false,
        'protectedServices': [],
      });
      final legacySecurity = jsonEncode({
        'user': userJson,
        'errorCause': null,
        'token': _tokens['access_token'],
        'refresh_token': _tokens['refresh_token'],
        'expires': _tokens['expires'],
        'authHeader': '',
        'loginError': null,
        'passwordChanged': false,
        'passwordError': null,
        'changePasswordLoading': false,
      });
      // jsonEncode(...) produces the double-encoded string needed for setItem.
      // Wrapped in try/catch: onPageStarted runs this against whatever
      // document is current at that moment, which can be a blank,
      // opaque-origin placeholder where localStorage access itself throws.
      _localStorageJs =
          "try {"
          "window.localStorage.setItem('${_ccAppName(ccUrl)}:mapstore.persistence.security', ${jsonEncode(currentSecurity)});"
          "window.localStorage.setItem('mapstore2.persist.security', ${jsonEncode(legacySecurity)});"
          "} catch (e) {}";
    } catch (e, st) {
      // Silently falling back to an empty session here means MapStore loads
      // unauthenticated with no app-level error -- it shows its own login
      // mask instead, which looks like "the login doesn't work" even though
      // the stored CC credentials are fine. Record it so we can see what
      // actually broke (most likely _parseUserXml choking on the GeoStore
      // user-details XML) instead of only hearing "login doesn't work".
      _recordNonFatal(e, st, reason: 'build_and_load_map_security_injection_failed');
      _localStorageJs =
          "try { window.localStorage.setItem('mapstore2.persist.security', ''); } catch (e) {}";
    }

    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    if (mounted) setState(() => _status = _Status.ready);
    _controller.loadRequest(Uri.parse(ccUrl));
  }

  // Event mail links: zoom to an extent within the app's own configured
  // MapStore context instead of a server-provided viewer id (which is only
  // meant for desktop browser links). A hash-only change doesn't work:
  // MapStore discards the already-loaded map state on every hashchange that
  // isn't a REPLACE (reducers/map.js), regardless of what the new hash
  // contains -- confirmed (in the SAIMOS Guard fork of this app) by
  // inspecting the (non-minified) MapStore source and reproducing it live.
  // A ZOOM_TO_EXTENT action is only ever picked up on a full page navigation
  // where the URL also changes before the '#', so it reaches
  // queryParamsOnMapEpic as part of a fresh bootstrap instead of a discarded
  // hashchange. Once the page is ready, _applyPendingEventZoom() does
  // exactly that: adds a cache-busting query param before the fragment and
  // reloads via loadRequest. The already-persisted localStorage session
  // (re-injected by onPageStarted) means this doesn't need to repeat the
  // GeoStore auth flow.
  void openEvent({required List<double> extent}) {
    _pendingEventExtent = extent;
    if (_status == _Status.ready) {
      _applyPendingEventZoom();
    } else if (_status == _Status.error) {
      _reload();
    }
    // _Status.loading: a load is already in flight; onPageFinished picks up
    // the pending extent once it settles.
  }

  void _applyPendingEventZoom() {
    final extent = _pendingEventExtent;
    if (extent == null) return;
    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    final uri = Uri.tryParse(ccUrl);
    if (uri == null) return;
    _pendingEventExtent = null;
    final hash = uri.fragment;
    final actions = jsonEncode([
      {'type': 'ZOOM_TO_EXTENT', 'extent': extent, 'crs': 'EPSG:4326'}
    ]);
    final hashSeparator = hash.contains('?') ? '&' : '?';
    final newHash = '$hash$hashSeparator' 'actions=${Uri.encodeComponent(actions)}';
    final queryParams = Map<String, String>.from(uri.queryParameters)
      ..['t'] = DateTime.now().millisecondsSinceEpoch.toString();
    _controller.loadRequest(uri.replace(queryParameters: queryParams, fragment: newHash));
  }

  // Converts GeoStore XML user details to a JSON-compatible Map,
  // matching the structure produced by Android's XmlToJson library.
  Map<String, dynamic> _parseUserXml(String xmlString) {
    final doc = XmlDocument.parse(xmlString);
    final coercions = <String, dynamic Function(String)>{
      '/id': (v) => int.tryParse(v) ?? v,
      '/enabled': (v) => v == 'true',
      '/groups/group/id': (v) => int.tryParse(v) ?? v,
      '/groups/group/enabled': (v) => v == 'true',
    };
    return _parseElement(doc.rootElement, coercions, '/');
  }

  Map<String, dynamic> _parseElement(
    XmlElement el,
    Map<String, dynamic Function(String)> coercions,
    String path,
  ) {
    final result = <String, dynamic>{};

    for (final attr in el.attributes) {
      final key = attr.name.local;
      final coerce = coercions['$path$key'];
      result[key] = coerce != null ? coerce(attr.value) : attr.value;
    }

    // Group sibling elements by tag to distinguish single vs. repeated
    final childGroups = <String, List<XmlElement>>{};
    for (final child in el.childElements) {
      childGroups.putIfAbsent(child.name.local, () => []).add(child);
    }

    for (final entry in childGroups.entries) {
      final tag = entry.key;
      final children = entry.value;
      final childPath = '$path$tag/';

      dynamic parse(XmlElement child) => child.childElements.isEmpty
          ? child.innerText
          : _parseElement(child, coercions, childPath);

      result[tag] = children.length == 1 ? parse(children[0]) : children.map(parse).toList();
    }

    return result;
  }

  void _showError(String message, {bool needsSettings = false}) {
    if (mounted) {
      setState(() {
        _status = _Status.error;
        _errorMessage = message;
        _errorNeedsSettings = needsSettings;
      });
    }
  }

  void _showSnackbar(String message) {
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));
    }
  }

  // Records a Crashlytics non-fatal, never letting the recordError() call
  // itself escalate into a fatal crash: Crashlytics' own platform-channel
  // call can apparently fail (observed in the field for the
  // webview_content_process_terminated case below), and since recordError()
  // returns an unawaited Future at every call site here, a rejection would
  // otherwise reach PlatformDispatcher.instance.onError and get re-recorded
  // as fatal (see main.dart) -- turning a logging failure into the very
  // crash it was meant to report.
  void _recordNonFatal(
    Object error,
    StackTrace? stack, {
    required String reason,
    Iterable<Object> information = const [],
  }) {
    FirebaseCrashlytics.instance
        .recordError(error, stack, reason: reason, information: information, fatal: false)
        .catchError((_, _) {});
  }

  // runJavaScript() in onPageStarted can throw (FWFEvaluateJavaScriptError).
  // The exact cause isn't confirmed: plausibly iOS reclaiming the WebView's
  // content process in the background (the same condition
  // onWebResourceError's webContentProcessTerminated handles, just hitting a
  // JS evaluation instead of a page load), but a JS-side exception (e.g.
  // localStorage access throwing on the blank, opaque-origin document
  // onPageStarted fires against before the real page has loaded) is at
  // least as plausible. Uncaught, this would otherwise surface as a fatal
  // crash via PlatformDispatcher.instance.onError (see main.dart); record
  // it as non-fatal instead. The underlying NSError's code/domain/userInfo
  // (when present) are attached to tell the two apart from the next
  // Crashlytics report -- read dynamically and defensively, since
  // webview_flutter_wkwebview doesn't publicly export its NSError type. No
  // explicit reload here: onWebResourceError fires for the
  // webContentProcessTerminated case and already reloads.
  void _recordJsEvalError(Object error, StackTrace stack) {
    var information = const <Object>[];
    try {
      final details = (error as PlatformException).details;
      information = ['NSError code=${details.code} domain=${details.domain} ${details.userInfo}'];
    } catch (_) {}
    _recordNonFatal(error, stack, reason: 'webview_js_eval_error', information: information);
  }

  // MapStore's own UI chunks failed to arrive in time (see
  // _slowChunkLoadWatchdogJs) -- most likely the CC server is overloaded.
  // Reload once or twice in case it was transient; past that, stop retrying
  // silently and tell the user instead of reloading forever.
  void _handleSlowChunkLoad() {
    _recordNonFatal(
      Exception('MapStore chunk.js still pending 15s after page load'),
      null,
      reason: 'mapstore_slow_chunk_load',
    );
    if (_slowChunkLoadRetries < 2) {
      _slowChunkLoadRetries++;
      _controller.reload();
    } else {
      _showSnackbar(AppLocalizations.of(context)!.ccSlowServerWarning);
    }
  }

  void refresh() => _reload();

  Future<void> _reload() async {
    setState(() {
      _status = _Status.loading;
      _errorMessage = '';
      _errorNeedsSettings = false;
      _tokens = {};
      _userDetailsXml = '';
      _localStorageJs = '';
      _triedDbCommunicatorRegistration = false;
      _registerServiceList = [
        'saimosws/services/manage_tracking_deviceid',
        'saimosws/services/manage_guardtracker_device',
      ];
      _serviceIndex = 0;
      _stayInWords = ['/saimoscc/', '/saimosws/', '/mapstore/', '/ms/', '/cc-com/'];
      _slowChunkLoadRetries = 0;
    });
    await _controller.loadRequest(Uri.parse('about:blank'));
    _startFlow();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('YouMapPics'),
        actions: [
          IconButton(
            icon: const Icon(Icons.warning_amber_rounded),
            tooltip: AppLocalizations.of(context)!.sosAction,
            onPressed: createEventHere,
          ),
          if (_status != _Status.loading)
            IconButton(
              icon: const Icon(Icons.refresh),
              onPressed: _reload,
            ),
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (_) => MainScreen(key: mainScreenKey)),
            ),
          ),
        ],
      ),
      body: switch (_status) {
        _Status.loading => const Center(child: CircularProgressIndicator()),
        _Status.error => Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.error_outline, size: 48, color: Colors.red),
                  const SizedBox(height: 16),
                  Text(_errorMessage, textAlign: TextAlign.center),
                  const SizedBox(height: 24),
                  if (!_errorNeedsSettings) ...[
                    FilledButton(
                      onPressed: _reload,
                      child: Text(AppLocalizations.of(context)!.retryButton),
                    ),
                    const SizedBox(height: 12),
                  ],
                  FilledButton(
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute(builder: (_) => MainScreen(key: mainScreenKey)),
                    ),
                    child: Text(AppLocalizations.of(context)!.settingsButton),
                  ),
                ],
              ),
            ),
          ),
        _Status.ready => WebViewWidget(controller: _controller),
      },
    );
  }
}
