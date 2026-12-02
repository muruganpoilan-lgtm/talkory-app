import 'dart:async';
import 'package:agora_rtc_engine/agora_rtc_engine.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:vibration/vibration.dart';
import 'agora_warm.dart';
import 'api.dart';
import 'gift_sheet.dart';
import 'reports.dart';
import 'ringer.dart';
import 'widgets.dart';

/// In-call screen: joins the Agora channel, shows the timer, mute and end buttons.
class CallScreen extends StatefulWidget {
  const CallScreen({super.key, required this.api, required this.session, required this.peerName, this.onAddCredits, this.peerFemale = true});
  final Api api;
  final CallSession session;
  final String peerName;
  final bool peerFemale; // which default avatar to show for the other person
  final VoidCallback? onAddCredits; // user app: opens the wallet over the call

  @override
  State<CallScreen> createState() => _CallScreenState();
}

class _CallScreenState extends State<CallScreen> {
  /// User app: open the gift shop over the call. The gift goes to the host on this call.
  Future<void> _gift() async {
    final r = await showGiftSheet(context, widget.api, callId: widget.session.callId, hostName: widget.peerName, onAddCoins: widget.onAddCredits);
    if (r == null || !mounted) return;
    final g = r['gift'] as Map;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${g['emoji']} ${g['name']} sent to ${widget.peerName}')));
  }

  // How long a call survives a network blip before it is given up.
  static const _graceSeconds = 45; // waiting for the other side to come back
  static const _peerDeadSeconds = 25; // other app has not reached the server for this long: it is really gone, stop waiting
  static const _ownDeadPolls = 9; // our own failed status polls (5s apart) before we give up: 45s

  RtcEngine? _engine;
  Timer? _timer, _poll, _grace;
  int? _secondsLeft;
  bool _warned2 = false, _warned1 = false, _warnedFree = false; // vibration alerts already given (2 min, 1 min, free call 10s)
  bool _host = false; // host app: the caller's balance decides the end, there is nothing to top up here
  int _seconds = 0;
  final DateTime _startedAt = DateTime.now(); // when this screen opened: connect time is measured from here
  int? _connectMs; // milliseconds until the other side joined (sent in the call report)
  bool _reconnecting = false; // our own connection is being re-established: Agora retries by itself
  bool _peerGone = false; // other side fell off the audio channel, waiting for them to come back
  int _pollFails = 0; // status polls failed in a row: how long we have been off the network
  int? _peerSeen; // seconds since the other app last reached the server
  bool _connected = false, _muted = false, _leaving = false, _speaker = false, _free = false;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final mic = await Permission.microphone.request();
    if (!mic.isGranted) return _leave('Microphone permission is required for calls', 'mic_denied');

    final engine = await AgoraWarm.take(widget.session.appId); // usually already started while the phone was ringing
    _engine = engine;
    if (_leaving) { // ended while the engine was starting
      try { await engine.release(); } catch (_) {}
      return;
    }
    Ringer.instance.inCall = true; // no chat beeps through the media player during the call
    Ringer.instance.stopRing(); // the incoming ring, if it is still playing
    // Voice-call audio: "chatroom" keeps the phone in call mode for the whole call, so the phone's own echo
    // cancellation stays on (no echo, no robotic voice). AI noise suppression removes fans, traffic and hiss.
    try {
      await engine.setAudioProfile(profile: AudioProfileType.audioProfileDefault, scenario: AudioScenarioType.audioScenarioChatroom);
    } catch (_) {}
    try {
      await engine.setAINSMode(enabled: true, mode: AudioAinsMode.ainsModeBalanced);
    } catch (_) {}
    engine.registerEventHandler(RtcEngineEventHandler(
      onUserJoined: (conn, uid, elapsed) {
        if (!mounted) return;
        _stopRingback();
        _connectMs ??= DateTime.now().difference(_startedAt).inMilliseconds;
        _grace?.cancel(); // they are back after a blip
        _grace = null;
        setState(() {
          _connected = true;
          _peerGone = false;
        });
        _timer ??= Timer.periodic(const Duration(seconds: 1), (_) {
          if (mounted) setState(() => _seconds++);
        });
        _poll ??= Timer.periodic(const Duration(seconds: 5), (_) => _checkStatus());
      },
      // They hung up: end now. They dropped off (no packets for 20s): wait, their network may come back.
      onUserOffline: (conn, uid, reason) {
        if (reason == UserOfflineReasonType.userOfflineQuit || !_connected) {
          _leave(null, 'other_left');
          return;
        }
        _peerLost();
      },
      // Our own connection. Agora rejoins the channel by itself; we just tell the user what is happening.
      onConnectionStateChanged: (conn, state, reason) {
        if (!mounted || _leaving) return;
        if (state == ConnectionStateType.connectionStateFailed) {
          _leave('Call ended: connection lost', 'network');
          return;
        }
        final down = state == ConnectionStateType.connectionStateReconnecting;
        if (down != _reconnecting) setState(() => _reconnecting = down);
      },
    ));
    await engine.joinChannel(
      token: widget.session.token,
      channelId: widget.session.channel,
      uid: widget.session.uid,
      options: const ChannelMediaOptions(
        clientRoleType: ClientRoleType.clientRoleBroadcaster,
        channelProfile: ChannelProfileType.channelProfileCommunication,
        publishMicrophoneTrack: true,
        autoSubscribeAudio: true,
      ),
    );
    // Also watch the call while it is still ringing, so a decline or no-answer closes this screen
    _poll ??= Timer.periodic(const Duration(seconds: 3), (_) => _checkStatus());
    if (!_connected && !_leaving) _startRingback(); // ringback tone for the caller
  }

  // The caller hears the ringback through Agora (heard only on this phone), not the media player,
  // so the phone never leaves call mode.
  bool _ringback = false;
  Future<void> _startRingback() async {
    final path = await Ringer.instance.ringbackFile();
    final engine = _engine;
    if (path == null || engine == null || _connected || _leaving) return;
    try {
      await engine.startAudioMixing(filePath: path, loopback: true, cycle: -1);
      _ringback = true;
    } catch (_) {}
  }

  Future<void> _stopRingback() async {
    if (!_ringback) return;
    _ringback = false;
    try { await _engine?.stopAudioMixing(); } catch (_) {}
  }

  /// The other side's audio went quiet. Hold the call open for a short while in case it is only a blip.
  void _peerLost() {
    if (_leaving || _peerGone || !mounted) return;
    setState(() => _peerGone = true);
    _grace?.cancel();
    _grace = Timer(const Duration(seconds: _graceSeconds), () {
      if (!_leaving) _leave('Call ended: connection lost', 'network');
    });
  }

  /// Warns the user when talk time is running low, and leaves if the server already ended the call.
  Future<void> _checkStatus() async {
    if (_leaving) return;
    try {
      final s = await widget.api.callStatus(widget.session.callId);
      if (!mounted || _leaving) return;
      _pollFails = 0;
      _peerSeen = s['peerSeen'] as int?;
      // The other app has stopped reaching the server altogether: it is closed or its phone is off,
      // so there is nothing to wait for.
      if (_peerGone && _peerSeen != null && _peerSeen! > _peerDeadSeconds) {
        return _leave('Call ended: connection lost', 'network');
      }
      if (s['status'] == 'ringing') return; // still ringing on the other phone
      if (s['status'] != 'active') {
        return _leave(
          s['status'] == 'rejected' ? 'Call declined' : !_connected ? 'No answer' : _free ? 'Free call ended' : (_secondsLeft ?? 999) <= 30 ? 'Call ended: balance used up' : 'Call ended',
          s['status'] == 'rejected' ? 'declined' : !_connected ? 'no_answer' : _free ? 'free_ended' : (_secondsLeft ?? 999) <= 30 ? 'balance' : 'ended',
        );
      }
      final left = s['secondsLeft'] as int?;
      final free = s['free'] == true;
      if (free && left != null && left <= 10 && !_warnedFree) {
        _warnedFree = true;
        _buzz(2); // free call: 30 seconds left
      }
      if (!free && left != null) {
        if (left <= 120 && !_warned2) {
          _warned2 = true;
          _buzz(4); // 2 minutes left: strong vibration
        } else if (left <= 60 && !_warned1) {
          _warned1 = true;
          _buzz(2); // 1 minute left
        }
        if (left > 120) { _warned2 = false; _warned1 = false; } // topped up: alerts can fire again
      }
      setState(() {
        _secondsLeft = left;
        _free = free;
        _host = s['isHost'] == true;
      });
    } catch (_) {
      // Could not reach the server. A blip is normal, so try again in 5s; give up once our own network
      // has been down long enough that the call cannot be saved.
      if (!mounted || _leaving) return;
      _pollFails++;
      if (_pollFails >= _ownDeadPolls) return _leave('Call ended: no network', 'network');
      if (_pollFails == 2 && !_reconnecting) setState(() => _reconnecting = true); // 10s with no server: say so
    }
  }

  /// Vibrates the phone: real long pulses where the phone allows it, touch feedback otherwise.
  Future<void> _buzz(int pulses) async {
    try {
      if (await Vibration.hasVibrator() == true) {
        final pattern = <int>[0];
        for (var i = 0; i < pulses; i++) {
          pattern.addAll([600, 300]);
        }
        await Vibration.vibrate(pattern: pattern);
        return;
      }
    } catch (_) {} // no vibrator or not allowed: fall back below
    for (var i = 0; i < pulses && mounted && !_leaving; i++) {
      HapticFeedback.heavyImpact();
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
  }

  /// Ends the call. [reason] is what the call report says (must match REASONS in backend reports.js).
  Future<void> _leave([String? message, String reason = 'hung_up']) async {
    if (_leaving) return;
    _leaving = true;
    Ringer.instance.stopRing();
    Ringer.instance.inCall = false;
    await _stopRingback();
    _timer?.cancel();
    _poll?.cancel();
    _grace?.cancel();
    try {
      await _engine?.leaveChannel();
      await _engine?.release();
    } catch (_) {}
    // Anonymous quality report for the admin panel: connect time, length, why it ended. Never blocks leaving.
    AppReports.call(
      api: widget.api,
      callId: widget.session.callId,
      connectMs: _connectMs,
      durationS: _seconds,
      endReason: reason,
      netQuality: null,
    );
    try {
      await widget.api.endCall(widget.session.callId);
    } catch (_) {} // already ended by the other side or the server
    if (!mounted) return;
    if (message != null) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    Navigator.of(context).pop(_connected);
  }

  @override
  void dispose() {
    Ringer.instance.stopRing();
    Ringer.instance.inCall = false;
    _timer?.cancel();
    _poll?.cancel();
    _grace?.cancel();
    super.dispose();
  }

  /// What the banner says: the user is asked to add coins, the host is told the caller's time is running out.
  String get _warningText {
    final left = _secondsLeft ?? 0;
    final when = left > 60 ? 'about ${(left / 60).ceil()} minutes' : 'about ${left}s';
    if (_free) return 'Free call ends in $when.';
    if (_host) return "Caller's balance is low: this call will end in $when.";
    return left > 60 ? 'Low balance: your call will end in $when. Special offer: ₹99 for 375 coins.' : 'Only $when left! Get 375 coins for ₹99 and keep talking.';
  }

  String get _clock {
    final m = (_seconds ~/ 60).toString().padLeft(2, '0');
    final s = (_seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _leave();
      },
      child: Scaffold(
        backgroundColor: scheme.surfaceContainerHighest,
        body: SafeArea(
          child: Column(
            children: [
              const Spacer(),
              AvatarFigure(female: widget.peerFemale, radius: 56, seed: AvatarFigure.seedOf(widget.peerName)),
              const SizedBox(height: 16),
              Text(widget.peerName, style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 8),
              Text(_connected ? _clock : 'Ringing…', style: Theme.of(context).textTheme.titleMedium),
              // Network trouble: say so, so nobody hangs up thinking the app broke. The call keeps itself alive.
              if (_connected && (_reconnecting || _peerGone)) ...[
                const SizedBox(height: 12),
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 10),
                    Text(
                      _peerGone ? 'Reconnecting ${widget.peerName}…' : 'Reconnecting…',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
              ],
              if (_secondsLeft != null && _secondsLeft! <= (_free ? 30 : 120)) ...[
                const SizedBox(height: 24),
                Container(
                  margin: const EdgeInsets.symmetric(horizontal: 24),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: _secondsLeft! <= 30 ? Colors.red.shade100 : Colors.amber.shade100,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(children: [
                    const Icon(Icons.timer_outlined, color: Colors.black87),
                    const SizedBox(width: 12),
                    Expanded(child: Text(_warningText, style: const TextStyle(color: Colors.black87))),
                    if (widget.onAddCredits != null && !_free && !_host)
                      FilledButton(onPressed: widget.onAddCredits, child: const Text('₹99 offer')),
                  ]),
                ),
              ],
              const Spacer(),
              Padding(
                padding: const EdgeInsets.only(bottom: 48),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    IconButton.filledTonal(
                      iconSize: 32,
                      onPressed: () {
                        setState(() => _muted = !_muted);
                        _engine?.muteLocalAudioStream(_muted);
                      },
                      icon: Icon(_muted ? Icons.mic_off : Icons.mic),
                    ),
                    const SizedBox(width: 32),
                    IconButton.filledTonal(
                      iconSize: 32,
                      onPressed: () {
                        setState(() => _speaker = !_speaker);
                        _engine?.setEnableSpeakerphone(_speaker);
                      },
                      icon: Icon(_speaker ? Icons.volume_up : Icons.volume_down),
                    ),
                    if (widget.onAddCredits != null) ...[
                      const SizedBox(width: 32),
                      IconButton.filledTonal(
                        iconSize: 32,
                        tooltip: 'Send a gift',
                        onPressed: _gift,
                        icon: Icon(Icons.card_giftcard, color: Colors.pink.shade400),
                      ),
                    ],
                    const SizedBox(width: 32),
                    IconButton.filled(
                      iconSize: 32,
                      style: IconButton.styleFrom(backgroundColor: Colors.red, foregroundColor: Colors.white),
                      onPressed: _leave,
                      icon: const Icon(Icons.call_end),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
