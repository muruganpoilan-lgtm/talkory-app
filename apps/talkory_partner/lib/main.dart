import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:talkory_core/talkory_core.dart';
import 'app_lock.dart';
import 'setup_gate.dart';
import 'push_service.dart';

/// Firebase from --dart-define values (no google-services.json needed), else the platform config files.
/// Returns false if Firebase is not configured: the app then works, just without incoming-call alerts.
Future<bool> initFirebase() async {
  try {
    const apiKey = String.fromEnvironment('FIREBASE_API_KEY');
    if (apiKey.isEmpty) {
      await Firebase.initializeApp();
    } else {
      await Firebase.initializeApp(
        options: const FirebaseOptions(
          apiKey: apiKey,
          appId: String.fromEnvironment('FIREBASE_APP_ID'),
          messagingSenderId: String.fromEnvironment('FIREBASE_SENDER_ID'),
          projectId: String.fromEnvironment('FIREBASE_PROJECT_ID'),
        ),
      );
    }
    return true;
  } catch (_) {
    return false;
  }
}

/// Runs when a push arrives while the app is in the background or killed (Android).
@pragma('vm:entry-point')
Future<void> firebaseBackgroundHandler(RemoteMessage message) async {
  await initFirebase();
  // App closed or in the background with the lock on: do not ring, end the call for the caller.
  await AppLock.load();
  final callId = message.data['callId'] as String?;
  if (AppLock.pin.value != null && message.data['type'] == 'incoming_call' && callId != null) {
    final api = Api();
    await api.load();
    try {
      await api.rejectCall(callId);
    } catch (_) {}
    return;
  }
  await handlePushData(message.data);
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (await initFirebase()) FirebaseMessaging.onBackgroundMessage(firebaseBackgroundHandler);

  final api = Api();
  await api.load();
  await loadAppLanguage();
  await AppLock.load();
  AdminCallWatcher.blocked = () => AppLock.blocksCalls;
  AppReports.init(api); // crash and call-quality reports (App health in the admin panel)
  runApp(PartnerApp(api: api));
}

/// The host app uses a white background (the user and admin apps keep the shared look).
ThemeData _whiteTheme() {
  final base = talkoryTheme(const Color(0xFF5B3DF5));
  return base.copyWith(
    scaffoldBackgroundColor: Colors.white,
    appBarTheme: base.appBarTheme.copyWith(backgroundColor: Colors.white),
  );
}

class PartnerApp extends StatefulWidget {
  const PartnerApp({super.key, required this.api});
  final Api api;
  @override
  State<PartnerApp> createState() => _PartnerAppState();
}

class _PartnerAppState extends State<PartnerApp> {
  late bool _loggedIn = widget.api.token != null;

  Future<void> _logout() async {
    try {
      await widget.api.setOnline(false); // don't stay listed as online after signing out
    } catch (_) {}
    await PushService.instance.stop();
    await widget.api.logout();
    await AppLock.clear();
    if (mounted) setState(() => _loggedIn = false);
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Talkory Partner',
      navigatorKey: navigatorKey,
      debugShowCheckedModeBanner: false,
      theme: _whiteTheme(),
      builder: (context, child) => AppLockGate(
          api: widget.api,
          onForgot: () async {
            await AppLock.forgetDevice();
            navigatorKey.currentState?.popUntil((r) => r.isFirst);
            await _logout();
          },
          child: child!),
      home: SplashGate(subtitle: 'Partner', child: _loggedIn
          ? SetupGate(api: widget.api, onLogout: _logout) // dashboard only after KYC is approved and the agreement is signed
          : LoginScreen(
              api: widget.api,
              role: 'partner',
              title: 'Talkory Partner',
              onLoggedIn: () => setState(() => _loggedIn = true),
            )),
    );
  }
}
