import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'slip_subscription_sheet.dart';

//=========================================================================
// access_gate.dart
//   One gate for the whole app. Sign-in (phone + PIN, checked by the
//   backend), fingerprint quick unlock, and a paywall for users without
//   access. Admins, the 7-day free waiver and active subscribers get in.
//=========================================================================

const String _apiBase = 'https://my-betting-companion.onrender.com';
const Color _teal = Color(0xFF008080);

const String _phoneKey = 'session_phone';
const String _bioKey = 'session_biometric_enabled';
const String _bgTimeKey = 'session_background_ms';
const int _relockMinutes = 5;

final LocalAuthentication _localAuth = LocalAuthentication();

// ---------------------------------------------------------------- models
class AccessState {
  final bool hasAccess;
  final bool isAdmin;
  final int remainingWaiverDays;

  const AccessState({
    required this.hasAccess,
    required this.isAdmin,
    this.remainingWaiverDays = 0,
  });

  /// Admins, waiver users and subscribers all count as allowed.
  bool get allowed => hasAccess || isAdmin;

  factory AccessState.fromJson(Map<String, dynamic> j) => AccessState(
        hasAccess: j['hasAccess'] == true,
        isAdmin: j['isAdmin'] == true,
        remainingWaiverDays: (j['remainingWaiverDays'] as num?)?.toInt() ?? 0,
      );
}

class AccessError implements Exception {
  final int code;
  final String message;

  AccessError(this.code, this.message);

  @override
  String toString() => message;
}

// ---------------------------------------------------------------- backend
class AccessApi {
  static Future<Map<String, dynamic>> _post(
    String path,
    Map<String, dynamic> body,
  ) async {
    final res = await http
        .post(
          Uri.parse('$_apiBase$path'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 50));

    Map<String, dynamic> map = {};
    try {
      final decoded = jsonDecode(res.body.isEmpty ? '{}' : res.body);
      if (decoded is Map) map = Map<String, dynamic>.from(decoded);
    } catch (_) {
      // Not JSON, so the error below will carry only the status code.
    }
    if (res.statusCode != 200) {
      throw AccessError(
        res.statusCode,
        map['error']?.toString() ?? 'Server error (${res.statusCode})',
      );
    }
    return map;
  }

  /// Creates the account on first use (with the 7-day free waiver), or checks
  /// the PIN against the stored one. Throws AccessError with code 401 when the
  /// PIN is wrong.
  static Future<AccessState> login(String phone, String pin) async =>
      AccessState.fromJson(
        await _post('/api/access/login', {'phone': phone, 'pin': pin}),
      );

  /// Access for a phone that already signed in on this device. Used after
  /// the fingerprint unlock. Throws AccessError with code 404 if unknown.
  static Future<AccessState> status(String phone) async =>
      AccessState.fromJson(
        await _post('/api/access/status', {'phone': phone}),
      );
}

// ---------------------------------------------------------------- session
class AccessSession {
  static Future<String?> phone() async =>
      (await SharedPreferences.getInstance()).getString(_phoneKey);

  static Future<void> save(String phone) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_phoneKey, phone);
  }

  /// On by default. Switch off with setBiometric(false) if the user wants PIN only.
  static Future<bool> biometricEnabled() async =>
      (await SharedPreferences.getInstance()).getBool(_bioKey) ?? true;

  static Future<void> setBiometric(bool on) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_bioKey, on);
  }

  static Future<void> signOut() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_phoneKey);
    await prefs.remove(_bgTimeKey);
  }
}

// ---------------------------------------------------------------- fingerprint
Future<bool> _canUseFingerprint() async {
  try {
    return await _localAuth.isDeviceSupported() &&
        await _localAuth.canCheckBiometrics;
  } catch (_) {
    return false;
  }
}

/// Returns null when the fingerprint (or phone passcode) works, otherwise the
/// reason it did not, so the user sees the real cause.
Future<String?> _askFingerprint() async {
  try {
    final bool ok = await _localAuth.authenticate(
      localizedReason: 'Unlock My Betting Companion',
      options: const AuthenticationOptions(
        biometricOnly: false, // lets the phone passcode work as a fallback
        stickyAuth: true,
      ),
    );
    return ok
        ? null
        : 'The fingerprint prompt was cancelled. Try again or use your PIN.';
  } catch (e) {
    return 'Fingerprint error: $e';
  }
}

// ---------------------------------------------------------------- gate
enum _Stage { loading, signIn, locked, paywall, open }

class AccessGate extends StatefulWidget {
  final Widget child;

  const AccessGate({super.key, required this.child});

  @override
  State<AccessGate> createState() => _AccessGateState();
}

class _AccessGateState extends State<AccessGate> with WidgetsBindingObserver {
  _Stage _stage = _Stage.loading;
  String _phone = '';
  String _message = '';
  bool _busy = false;
  bool _canFingerprint = false;

  /// True once the user has passed sign-in or the fingerprint in this session.
  /// "Try again" is only offered after that, so it can't skip the lock.
  bool _authed = false;
  bool _networkError = false;

  final TextEditingController _phoneCtl = TextEditingController();
  final TextEditingController _pinCtl = TextEditingController();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _start();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _phoneCtl.dispose();
    _pinCtl.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ start up
  Future<void> _start() async {
    final phone = await AccessSession.phone();
    _canFingerprint = await _canUseFingerprint();
    if (!mounted) return;

    if (phone == null || phone.isEmpty) {
      setState(() => _stage = _Stage.signIn);
      return;
    }

    _phone = phone;
    _phoneCtl.text = phone;

    if (_canFingerprint && await AccessSession.biometricEnabled()) {
      setState(() => _stage = _Stage.locked);
      return;
    }

    // No fingerprint set up: the saved sign-in is trusted, so check access.
    _authed = true;
    await _checkAccess();
  }

  // ------------------------------------------------------------ lifecycle
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _onLifecycle(state);
  }

  Future<void> _onLifecycle(AppLifecycleState state) async {
    if (_stage != _Stage.open && _stage != _Stage.paywall) return;
    final prefs = await SharedPreferences.getInstance();

    if (state == AppLifecycleState.paused) {
      await prefs.setInt(_bgTimeKey, DateTime.now().millisecondsSinceEpoch);
    } else if (state == AppLifecycleState.resumed) {
      final int bg = prefs.getInt(_bgTimeKey) ?? 0;
      final bool longAway = bg > 0 &&
          DateTime.now()
                  .difference(DateTime.fromMillisecondsSinceEpoch(bg))
                  .inMinutes >=
              _relockMinutes;
      if (longAway && mounted) {
        setState(() {
          _stage = _Stage.locked;
          _authed = false;
          _networkError = false;
          _message = '';
        });
      }
    }
  }

  // ------------------------------------------------------------ actions
  Future<void> _checkAccess() async {
    setState(() {
      _busy = true;
      _message = '';
    });
    try {
      final AccessState a = await AccessApi.status(_phone);
      if (!mounted) return;
      setState(() {
        _busy = false;
        _networkError = false;
        _stage = a.allowed ? _Stage.open : _Stage.paywall;
      });
    } catch (e) {
      if (!mounted) return;
      // An unknown phone has to sign in again. Anything else is a network
      // problem, and the app stays locked (it fails closed).
      if (e is AccessError && e.code == 404) {
        setState(() {
          _busy = false;
          _stage = _Stage.signIn;
          _message = 'This number is not registered. Sign in to continue.';
        });
        return;
      }
      setState(() {
        _busy = false;
        _networkError = true;
        _message = 'Could not reach the server. Check your connection.';
        if (_stage == _Stage.loading) _stage = _Stage.locked;
      });
    }
  }

  Future<void> _unlock() async {
    if (_busy) return;
    final String? problem = await _askFingerprint();
    if (!mounted) return;
    if (problem != null) {
      setState(() => _message = problem);
      return;
    }
    _authed = true;
    await _checkAccess();
  }

  Future<void> _signIn() async {
    final String phone = _phoneCtl.text.trim();
    final String pin = _pinCtl.text.trim();
    if (phone.length < 9) {
      setState(() => _message = 'Enter a valid phone number.');
      return;
    }
    if (!RegExp(r'^\d{4}$').hasMatch(pin)) {
      setState(() => _message = 'PIN must be 4 digits.');
      return;
    }

    setState(() {
      _busy = true;
      _message = '';
    });
    try {
      final AccessState a = await AccessApi.login(phone, pin);
      await AccessSession.save(phone);
      if (!mounted) return;
      _phone = phone;
      _authed = true;
      _pinCtl.clear();
      setState(() {
        _busy = false;
        _stage = a.allowed ? _Stage.open : _Stage.paywall;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _message = e is AccessError
            ? e.message
            : 'Could not reach the server. Try again.';
      });
    }
  }

  void _subscribe() {
    showSlipSubscriptionSheet(context, () async {
      await _checkAccess();
    });
  }

  Future<void> _signOut() async {
    await AccessSession.signOut();
    if (!mounted) return;
    _phone = '';
    _authed = false;
    _networkError = false;
    _phoneCtl.clear();
    _pinCtl.clear();
    setState(() {
      _stage = _Stage.signIn;
      _message = '';
    });
  }

  // ------------------------------------------------------------ views
  Widget _frame(List<Widget> children) {
    return Scaffold(
      body: Stack(
        fit: StackFit.expand,
        children: [
          // The app icon, covering the whole screen behind the content.
          Positioned.fill(
            child: Opacity(
              opacity: 0.12,
              child: Image.asset(
                'assets/app_icon.png',
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => const Center(
                  child: Icon(
                    Icons.account_balance_wallet,
                    size: 320,
                    color: _teal,
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: children,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _message0() {
    if (_message.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Text(
        _message,
        textAlign: TextAlign.center,
        style: const TextStyle(color: Colors.red, fontSize: 12),
      ),
    );
  }

  Widget _primaryButton(String label, VoidCallback? onPressed, {IconData? icon}) {
    return SizedBox(
      width: 280,
      height: 48,
      child: ElevatedButton.icon(
        style: ElevatedButton.styleFrom(
          backgroundColor: _teal,
          foregroundColor: Colors.white,
        ),
        icon: Icon(icon ?? Icons.check, size: 18),
        label: Text(label),
        onPressed: onPressed,
      ),
    );
  }

  Widget _signInView() {
    return _frame([
      const Icon(Icons.account_balance_wallet, size: 64, color: _teal),
      const SizedBox(height: 14),
      const Text(
        'My Betting Companion',
        style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 6),
      const Text(
        'Sign in with your phone number and 4-digit PIN.\n'
        'New here? Enter your phone number and PIN to register.',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, color: Colors.grey),
      ),
      const SizedBox(height: 20),
      SizedBox(
        width: 280,
        child: TextField(
          controller: _phoneCtl,
          keyboardType: TextInputType.phone,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: 'Phone number (e.g. 0712345678)',
          ),
        ),
      ),
      const SizedBox(height: 12),
      SizedBox(
        width: 280,
        child: TextField(
          controller: _pinCtl,
          obscureText: true,
          keyboardType: TextInputType.number,
          maxLength: 4,
          textAlign: TextAlign.center,
          decoration: const InputDecoration(
            border: OutlineInputBorder(),
            labelText: '4-digit PIN',
            counterText: '',
          ),
        ),
      ),
      _message0(),
      const SizedBox(height: 18),
      SizedBox(
        width: 280,
        height: 48,
        child: ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: _teal,
            foregroundColor: Colors.white,
          ),
          onPressed: _busy ? null : _signIn,
          child: _busy
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Text('Continue'),
        ),
      ),
    ]);
  }

  Widget _lockedView() {
    return _frame([
      const Icon(Icons.lock, size: 64, color: _teal),
      const SizedBox(height: 14),
      const Text(
        'Unlock to continue',
        style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 6),
      Text(
        _phone.isEmpty ? '' : 'Signed in as $_phone',
        style: const TextStyle(fontSize: 12, color: Colors.grey),
      ),
      _message0(),
      const SizedBox(height: 18),
      if (_canFingerprint)
        _primaryButton(
          'Unlock with fingerprint',
          _busy ? null : _unlock,
          icon: Icons.fingerprint,
        ),
      if (_canFingerprint) const SizedBox(height: 10),
      if (_authed && _networkError)
        _primaryButton('Try again', _busy ? null : _checkAccess,
            icon: Icons.refresh),
      if (_authed && _networkError) const SizedBox(height: 10),
      TextButton(
        onPressed: () => setState(() {
          _stage = _Stage.signIn;
          _message = '';
        }),
        child: const Text('Use PIN instead', style: TextStyle(color: _teal)),
      ),
      TextButton(
        onPressed: _signOut,
        child: const Text('Sign out'),
      ),
    ]);
  }

  Widget _paywallView() {
    return _frame([
      const Icon(Icons.workspace_premium, size: 64, color: _teal),
      const SizedBox(height: 14),
      const Text(
        'Subscribe to continue',
        style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 6),
      const Text(
        'Your free 7-day trial has ended. Subscribe to unlock slips, '
        'Prolific, insights and Bankroll.',
        textAlign: TextAlign.center,
        style: TextStyle(fontSize: 12, color: Colors.grey),
      ),
      _message0(),
      const SizedBox(height: 18),
      _primaryButton('Subscribe', _subscribe, icon: Icons.lock_open),
      const SizedBox(height: 10),
      TextButton(
        onPressed: _busy ? null : _checkAccess,
        child: const Text('Check again', style: TextStyle(color: _teal)),
      ),
      TextButton(
        onPressed: _signOut,
        child: const Text('Sign out'),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    if (_stage == _Stage.loading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator()),
      );
    }
    if (_stage == _Stage.signIn) return _signInView();
    if (_stage == _Stage.locked) return _lockedView();
    if (_stage == _Stage.paywall) return _paywallView();
    return widget.child;
  }
}
