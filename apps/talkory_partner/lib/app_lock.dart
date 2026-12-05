import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:talkory_core/talkory_core.dart';

/// "Lock Your App": a 4-digit PIN kept on this phone only. The app asks for it when it is opened
/// and when it comes back after more than [_grace] in the background.
/// While locked or off screen, calls do not ring and the host is shown as Busy.
class AppLock {
  static const _key = 'partner_lock_pin';
  static final pin = ValueNotifier<String?>(null);

  static const _wasOnlineKey = 'partner_lock_was_online';

  /// True while the lock screen is up.
  static bool locked = false;

  /// Goes up whenever the lock changes the host's status, so the Home tab reloads it.
  static final statusChanged = ValueNotifier<int>(0);

  static Future<void> load() async {
    pin.value = (await SharedPreferences.getInstance()).getString(_key);
    locked = pin.value != null;
  }

  /// Should an incoming call be turned away right now? Never during a call that is already connected.
  static bool get blocksCalls {
    if (pin.value == null || Ringer.instance.inCall) return false;
    final state = WidgetsBinding.instance.lifecycleState;
    return locked || (state != null && state != AppLifecycleState.resumed);
  }

  // One status change at a time, so a quick leave-and-return cannot finish in the wrong order.
  static Future<void> _queue = Future.value();

  /// busy = true: an online host becomes Busy. busy = false: puts her back Online if the lock made her Busy.
  static Future<void> setBusy(Api api, bool busy) => _queue = _queue.then((_) async {
        try {
          final prefs = await SharedPreferences.getInstance();
          final wasOnline = prefs.getBool(_wasOnlineKey) ?? false;
          if (busy ? wasOnline : !wasOnline) return;
          final status = (await api.myProfile())['status'];
          if (busy) {
            if (status != 'online') return;
            await prefs.setBool(_wasOnlineKey, true);
            await api.setStatus('busy');
          } else {
            if (status == 'busy') await api.setStatus('online');
            await prefs.remove(_wasOnlineKey);
          }
          statusChanged.value++;
        } catch (_) {} // no network: tried again the next time the lock changes
      });

  static Future<void> setPin(String value) async {
    await (await SharedPreferences.getInstance()).setString(_key, value);
    pin.value = value;
  }

  static Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_key);
    await prefs.remove(_wasOnlineKey);
    pin.value = null;
    locked = false;
  }

  /// Forgot PIN: also forget the remembered phone, so signing in again needs a fresh OTP.
  static Future<void> forgetDevice() async {
    final prefs = await SharedPreferences.getInstance();
    for (final k in prefs.getKeys().where((k) => k.startsWith('device:partner:')).toList()) {
      await prefs.remove(k);
    }
    await forgetLastPhone('partner');
    await clear();
  }
}

/// Covers the whole app with the PIN screen while locked. A call already connected stays on screen.
class AppLockGate extends StatefulWidget {
  const AppLockGate({super.key, required this.api, required this.child, required this.onForgot});
  final Api api;
  final Widget child;
  final Future<void> Function() onForgot;
  @override
  State<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends State<AppLockGate> with WidgetsBindingObserver {
  static const _grace = Duration(seconds: 30); // photo picker and permission boxes should not lock the app
  DateTime? _leftAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    Ringer.instance.callOnScreen.addListener(_refresh);
    AppLock.pin.addListener(_pinChanged);
    if (AppLock.locked && widget.api.token != null) AppLock.setBusy(widget.api, true);
    if (!AppLock.locked && widget.api.token != null) AppLock.setBusy(widget.api, false);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    Ringer.instance.callOnScreen.removeListener(_refresh);
    AppLock.pin.removeListener(_pinChanged);
    super.dispose();
  }

  // The call screen changes this while it is being closed, so redraw after the current frame.
  void _refresh() {
    if (AppLock.locked && !Ringer.instance.callOnScreen.value) AppLock.setBusy(widget.api, true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _pinChanged() {
    if (AppLock.pin.value == null && mounted) setState(() {});
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (AppLock.pin.value == null || widget.api.token == null) return;
    if (state == AppLifecycleState.paused) {
      _leftAt ??= DateTime.now();
      if (!Ringer.instance.inCall) AppLock.setBusy(widget.api, true);
    } else if (state == AppLifecycleState.resumed) {
      final left = _leftAt;
      _leftAt = null;
      if (left != null && DateTime.now().difference(left) > _grace) {
        FocusManager.instance.primaryFocus?.unfocus();
        setState(() => AppLock.locked = true);
      }
      if (!AppLock.locked) AppLock.setBusy(widget.api, false);
    }
  }

  void _unlock() {
    setState(() => AppLock.locked = false);
    AppLock.setBusy(widget.api, false);
  }

  @override
  Widget build(BuildContext context) {
    final show = AppLock.locked && AppLock.pin.value != null && !Ringer.instance.callOnScreen.value;
    return Stack(children: [
      widget.child,
      if (show)
        Positioned.fill(
          child: PinPad(
            title: 'Enter your PIN',
            onDone: (v) {
              if (v != AppLock.pin.value) return 'Wrong PIN. Try again.';
              _unlock();
              return null;
            },
            footer: TextButton(
              onPressed: () async {
                await widget.onForgot();
                if (mounted) setState(() {});
              },
              child: const Text('Forgot PIN? Log out'),
            ),
          ),
        ),
    ]);
  }
}

/// Four dots and a number pad. [onDone] returns an error message, or null when the PIN is accepted.
class PinPad extends StatefulWidget {
  const PinPad({super.key, required this.title, required this.onDone, this.footer});
  final String title;
  final String? Function(String pin) onDone;
  final Widget? footer;
  @override
  State<PinPad> createState() => _PinPadState();
}

class _PinPadState extends State<PinPad> {
  String _value = '';
  String? _error;

  void _tap(String digit) {
    if (_value.length >= 4) return;
    setState(() {
      _value += digit;
      _error = null;
    });
    if (_value.length < 4) return;
    final entered = _value;
    _value = '';
    final error = widget.onDone(entered);
    if (mounted) setState(() => _error = error);
  }

  Widget _key(String d) => SizedBox(
        width: 72,
        height: 72,
        child: TextButton(
          style: TextButton.styleFrom(shape: const CircleBorder(), backgroundColor: const Color(0xFFF5F5F5)),
          onPressed: () => _tap(d),
          child: Text(d, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w700, color: kInk)),
        ),
      );

  Widget _line(List<Widget> keys) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: keys),
      );

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white,
        child: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const Icon(Icons.lock, size: 40, color: kRoyal),
                const SizedBox(height: 14),
                Text(widget.title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: kInk)),
                const SizedBox(height: 18),
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  for (var i = 0; i < 4; i++)
                    Container(
                      width: 16,
                      height: 16,
                      margin: const EdgeInsets.symmetric(horizontal: 8),
                      decoration: BoxDecoration(
                          shape: BoxShape.circle, color: i < _value.length ? kRoyal : Colors.white, border: Border.all(color: kRoyal, width: 2)),
                    ),
                ]),
                SizedBox(height: 32, child: Center(child: Text(_error ?? '', style: const TextStyle(color: Colors.red)))),
                _line([_key('1'), _key('2'), _key('3')]),
                _line([_key('4'), _key('5'), _key('6')]),
                _line([_key('7'), _key('8'), _key('9')]),
                _line([
                  const SizedBox(width: 72),
                  _key('0'),
                  SizedBox(
                    width: 72,
                    child: IconButton(
                      icon: const Icon(Icons.backspace_outlined),
                      onPressed: () {
                        if (_value.isNotEmpty) setState(() => _value = _value.substring(0, _value.length - 1));
                      },
                    ),
                  ),
                ]),
                if (widget.footer != null) widget.footer!,
              ]),
            ),
          ),
        ),
      );
}

/// Opened by the switch in Profile: turning on asks for a new PIN twice, turning off asks for the current one.
class PinSetupScreen extends StatefulWidget {
  const PinSetupScreen({super.key, required this.turnOn});
  final bool turnOn;
  @override
  State<PinSetupScreen> createState() => _PinSetupScreenState();
}

class _PinSetupScreenState extends State<PinSetupScreen> {
  String? _first;

  String? _done(String v) {
    if (!widget.turnOn) {
      if (v != AppLock.pin.value) return 'Wrong PIN. Try again.';
      AppLock.clear();
      Navigator.pop(context);
      return null;
    }
    if (_first == null) {
      setState(() => _first = v);
      return null;
    }
    if (v != _first) {
      setState(() => _first = null);
      return 'PINs did not match. Start again.';
    }
    AppLock.setPin(v);
    Navigator.pop(context);
    return null;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(),
        body: PinPad(
          title: !widget.turnOn ? 'Enter your PIN' : _first == null ? 'Choose a 4-digit PIN' : 'Enter the PIN again',
          onDone: _done,
        ),
      );
}
