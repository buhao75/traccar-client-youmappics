import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:traccar_client/app_keys.dart';

import 'l10n/app_localizations.dart';
import 'preferences.dart';

/// Self-registration (`POST /cc-com/api/v1/auth/register`, see
/// doc/internal/account-management-concept.md section 6 in the saimos-cc/saimos repo). Activation
/// itself happens on a web page reached via the emailed link, not in the app - deliberately no
/// app deep-link (see the concept's section 4 for why).
class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key});

  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

enum _LoadState { loading, missingUrl, notAvailable, ready }

class _RegisterScreenState extends State<RegisterScreen> {
  final _usernameController = TextEditingController();
  final _emailController = TextEditingController();
  bool _acceptTerms = false;
  bool _submitting = false;
  bool _captchaRequired = false;
  _LoadState _state = _LoadState.loading;

  @override
  void initState() {
    super.initState();
    _loadInfo();
  }

  @override
  void dispose() {
    _usernameController.dispose();
    _emailController.dispose();
    super.dispose();
  }

  // Mirrors _origin() in settings_screen.dart/map_screen.dart.
  String _origin(String url) {
    final uri = Uri.parse(url.split('#')[0]);
    return '${uri.scheme}://${uri.host}${uri.hasPort ? ':${uri.port}' : ''}';
  }

  HttpClient _httpClient() => HttpClient()
    ..connectionTimeout = const Duration(seconds: 15)
    ..badCertificateCallback = (cert, host, port) => true;

  String? _ccOrigin() {
    final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
    if (!ccUrl.startsWith('https://')) return null;
    return _origin(ccUrl);
  }

  Future<void> _loadInfo() async {
    final origin = _ccOrigin();
    if (origin == null) {
      if (mounted) setState(() => _state = _LoadState.missingUrl);
      return;
    }

    try {
      final req = await _httpClient().getUrl(Uri.parse('$origin/cc-com/api/v1/auth/register/info'));
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();

      if (res.statusCode == 200) {
        final json = jsonDecode(body) as Map<String, dynamic>;
        final mode = json['mode'] as String? ?? 'disabled';
        if (!mounted) return;
        setState(() {
          _captchaRequired = json['captchaRequired'] == true;
          _state = mode == 'disabled' ? _LoadState.notAvailable : _LoadState.ready;
        });
      } else if (mounted) {
        setState(() => _state = _LoadState.notAvailable);
      }
    } catch (_) {
      if (mounted) setState(() => _state = _LoadState.notAvailable);
    }
  }

  /// Fetches an ALTCHA challenge and solves it (proof of work: find `number` with
  /// sha256(salt+number) == challenge), then returns the base64 ALTCHA payload the server expects
  /// in the `captcha` field of `POST /auth/register`. Runs the brute force in a separate isolate
  /// (`compute`) since it can take a perceptible amount of time and must not freeze the UI.
  Future<String?> _solveCaptcha(String origin) async {
    final req = await _httpClient().getUrl(Uri.parse('$origin/cc-com/api/v1/auth/register/challenge'));
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) return null;

    final challenge = jsonDecode(body) as Map<String, dynamic>;
    final number = await compute(_solveAltchaChallenge, {
      'salt': challenge['salt'] as String,
      'challenge': challenge['challenge'] as String,
      'maxnumber': challenge['maxnumber'] as int,
    });
    if (number == null) return null;

    return base64Encode(utf8.encode(jsonEncode({
      'algorithm': challenge['algorithm'],
      'challenge': challenge['challenge'],
      'number': number,
      'salt': challenge['salt'],
      'signature': challenge['signature'],
    })));
  }

  Future<void> _submit() async {
    final l10n = AppLocalizations.of(context)!;
    final username = _usernameController.text.trim();
    final email = _emailController.text.trim();

    if (username.isEmpty || email.isEmpty || !_acceptTerms) {
      messengerKey.currentState?.showSnackBar(SnackBar(content: Text(l10n.registerIncompleteError)));
      return;
    }

    final origin = _ccOrigin();
    if (origin == null) {
      messengerKey.currentState?.showSnackBar(SnackBar(content: Text(l10n.ccUrlRequiredError)));
      return;
    }
    final lang = Localizations.localeOf(context).languageCode;

    setState(() => _submitting = true);
    try {
      String? captcha;
      if (_captchaRequired) {
        captcha = await _solveCaptcha(origin);
        if (captcha == null) {
          if (mounted) {
            messengerKey.currentState?.showSnackBar(SnackBar(content: Text(l10n.registerCaptchaError)));
          }
          return;
        }
      }

      final req = await _httpClient().postUrl(Uri.parse('$origin/cc-com/api/v1/auth/register'));
      req.headers.set('content-type', 'application/json');
      req.write(jsonEncode({
        'username': username,
        'email': email,
        'lang': lang,
        'acceptTerms': true,
        if (captcha != null) 'captcha': captcha,
      }));
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();

      if (res.statusCode == 200) {
        if (mounted) {
          messengerKey.currentState?.showSnackBar(SnackBar(content: Text(l10n.registerSuccess)));
          Navigator.pop(context);
        }
        return;
      }

      String? msg;
      try {
        final json = jsonDecode(body) as Map<String, dynamic>;
        if (json['msg'] is String) msg = json['msg'] as String;
      } catch (_) {}
      if (mounted) {
        messengerKey.currentState?.showSnackBar(SnackBar(
          content: Text(msg ?? l10n.ccConnectionError('${res.statusCode} ${res.reasonPhrase}')),
        ));
      }
    } on SocketException catch (_) {
      final ccUrl = Preferences.instance.getString(Preferences.saimosccUrl) ?? '';
      if (mounted) {
        messengerKey.currentState?.showSnackBar(SnackBar(content: Text(l10n.ccConnectionTimeoutError(ccUrl))));
      }
    } catch (e) {
      if (mounted) {
        messengerKey.currentState?.showSnackBar(SnackBar(content: Text(l10n.ccConnectionError(e.toString()))));
      }
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.registerScreenTitle)),
      body: switch (_state) {
        _LoadState.loading => const Center(child: CircularProgressIndicator()),
        _LoadState.missingUrl => Padding(
            padding: const EdgeInsets.all(16),
            child: Text(l10n.ccUrlRequiredError),
          ),
        _LoadState.notAvailable => Padding(
            padding: const EdgeInsets.all(16),
            child: Text(l10n.registerNotAvailableHint),
          ),
        _LoadState.ready => ListView(
            padding: const EdgeInsets.all(16),
            children: [
              TextField(
                controller: _usernameController,
                decoration: InputDecoration(labelText: l10n.registerUsernameHint),
                enabled: !_submitting,
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _emailController,
                decoration: InputDecoration(labelText: l10n.registerEmailHint),
                keyboardType: TextInputType.emailAddress,
                enabled: !_submitting,
              ),
              const SizedBox(height: 12),
              CheckboxListTile(
                value: _acceptTerms,
                onChanged: _submitting ? null : (value) => setState(() => _acceptTerms = value ?? false),
                title: Text(l10n.registerAcceptTermsLabel),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
              ),
              const SizedBox(height: 12),
              if (_submitting)
                const Center(child: CircularProgressIndicator())
              else
                FilledButton(
                  onPressed: _submit,
                  child: Text(l10n.registerSubmitButton),
                ),
            ],
          ),
      },
    );
  }
}

/// Top-level so it can run in a separate isolate via `compute()`. Brute-forces `number` in
/// `[0, maxnumber]` until sha256(salt+number) matches the server's challenge hash (ALTCHA v1,
/// proof-of-work); returns null if no solution is found within maxnumber (shouldn't happen for a
/// challenge the server itself generated).
int? _solveAltchaChallenge(Map<String, dynamic> params) {
  final salt = params['salt'] as String;
  final challenge = params['challenge'] as String;
  final maxNumber = params['maxnumber'] as int;
  for (var number = 0; number <= maxNumber; number++) {
    final digest = sha256.convert(utf8.encode('$salt$number'));
    if (digest.toString() == challenge) return number;
  }
  return null;
}
