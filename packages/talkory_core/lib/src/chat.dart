import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:record/record.dart';
import 'agora_warm.dart';
import 'api.dart';
import 'block_reasons.dart';
import 'call_screen.dart';
import 'gift_sheet.dart';
import 'post_call_screen.dart';
import 'ringer.dart';
import 'theme.dart';
import 'widgets.dart';

final _hostCalling = <String>{};
final _userCalling = <String>{};

/// User only: call a host straight from the chat thread, e.g. by tapping the
/// "<host> is online. Call now!" notice. Mirrors the host card's call flow.
Future<void> startUserCall(BuildContext context, Api api, String hostId, String hostName, {VoidCallback? onAddCoins}) async {
  if (!_userCalling.add(hostId)) return;
  final nav = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);
  try {
    AgoraWarm.warm(); // start the call engine while the call request is on its way
    final session = await api.startCall(hostId);
    final connected = await nav.push<bool>(
      MaterialPageRoute(builder: (_) => CallScreen(api: api, session: session, peerName: hostName, onAddCredits: onAddCoins)),
    );
    if (connected == true) {
      await nav.push(MaterialPageRoute(
        builder: (_) => PostCallScreen(api: api, callId: session.callId, peerName: hostName, canRate: true),
      ));
    }
  } on ApiException catch (e) {
    if (e.status == 402) {
      messenger.showSnackBar(SnackBar(
        content: const Text('Not enough coins for this call.'),
        action: onAddCoins == null ? null : SnackBarAction(label: 'Add coins', onPressed: onAddCoins),
      ));
    } else {
      messenger.showSnackBar(SnackBar(content: Text(e.message)));
    }
  } catch (_) {
    messenger.showSnackBar(const SnackBar(content: Text('Network error. Try again.')));
  } finally {
    _userCalling.remove(hostId);
  }
}

/// Host only: ring a user from anywhere (chat list or chat screen). A user's own free call is short and daily,
/// then normal rates apply. Opens the call screen and, after a connected call, the post-call screen.
Future<void> startHostCall(BuildContext context, Api api, String userId, String userName) async {
  if (!_hostCalling.add(userId)) return;
  final nav = Navigator.of(context);
  final messenger = ScaffoldMessenger.of(context);
  try {
    // If this call would spend her own free minutes, say so first: she earns nothing for them.
    try {
      final s = await api.hostFreeStatus(userId);
      final gift = s['gift'] as Map?;
      if (gift != null && gift['used'] == true && context.mounted) {
        final mins = ((gift['seconds'] as num?) ?? 120) ~/ 60;
        final yes = await showDialog<bool>(
          context: context,
          builder: (d) => AlertDialog(
            title: Text('Give $userName $mins free minutes?'),
            content: Text('This would use your own free call. You will not earn for these $mins minutes. '
                'You get one every 3 hours.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(d, true), child: Text('Give $mins minutes')),
            ],
          ),
        );
        if (yes != true) return;
      }
    } catch (_) {} // could not check: ring anyway, the server decides what the call costs
    final session = await api.hostCall(userId);
    final connected = await nav.push<bool>(
      MaterialPageRoute(builder: (_) => CallScreen(api: api, session: session, peerName: userName, peerFemale: false)),
    );
    if (connected == true) {
      await nav.push(MaterialPageRoute(
        builder: (_) => PostCallScreen(api: api, callId: session.callId, peerName: userName, canRate: false),
      ));
    }
  } on ApiException catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  } catch (_) {
    messenger.showSnackBar(const SnackBar(content: Text('Network error. Try again.')));
  } finally {
    _hostCalling.remove(userId);
  }
}

/// Chat inbox, shared by both apps. [isUser] controls the hint text (users pay per message, hosts reply free).
class ChatTab extends StatefulWidget {
  const ChatTab({super.key, required this.api, required this.isUser, this.onBalanceChanged, this.onLogout, this.onAddCoins});
  final VoidCallback? onAddCoins; // user app: opens the wallet (used by the gift shop)
  final Api api;
  final bool isUser;
  final Future<void> Function()? onBalanceChanged;
  final VoidCallback? onLogout;
  @override
  State<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<ChatTab> {
  List<Map<String, dynamic>>? _threads;
  String? _error;
  Timer? _timer;
  final _search = TextEditingController();
  String _query = '';
  bool _searching = false; // the slim header swaps to a search field

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 15), (_) => _load());
  }

  @override
  void dispose() {
    _timer?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final t = await widget.api.chatThreads();
      if (mounted) setState(() { _threads = t; _error = null; });
    } on ApiException catch (e) {
      if (e.status == 401) return widget.onLogout?.call();
      if (mounted && _threads == null) setState(() => _error = e.message);
    } catch (_) {
      if (mounted && _threads == null) setState(() => _error = 'Network error. Pull down to retry.');
    }
  }

  String _ago(String? iso) {
    final t = DateTime.tryParse(iso ?? '')?.toLocal();
    if (t == null) return '';
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'now';
    if (d.inHours < 1) return '${d.inMinutes}m';
    if (d.inDays < 1) return '${d.inHours}h';
    return '${d.inDays}d';
  }

  @override
  Widget build(BuildContext context) {
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    final top = MediaQuery.of(context).padding.top;
    final shown = _threads?.where((t) => _query.isEmpty || (t['name'] as String).toLowerCase().contains(_query)).toList();
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: widget.isUser ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark,
      child: Column(children: [
        // Slim bar, same as the Call tab: title and a search icon that opens a small search field.
        Container(
          color: widget.isUser ? kRoyal : Colors.white,
          padding: EdgeInsets.fromLTRB(12, top + 6, 8, 6),
          child: SizedBox(
            height: 40,
            child: _searching
                ? Row(children: [
                    Expanded(
                      child: TextField(
                        controller: _search,
                        autofocus: true,
                        onChanged: (v) => setState(() => _query = v.trim().toLowerCase()),
                        textInputAction: TextInputAction.search,
                        decoration: InputDecoration(
                          hintText: 'Search names',
                          isDense: true,
                          filled: true,
                          fillColor: widget.isUser ? Colors.white : const Color(0xFFF2F2F2),
                          prefixIcon: const Icon(Icons.search, size: 20),
                          contentPadding: EdgeInsets.zero,
                          border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Close search',
                      icon: Icon(Icons.close, color: widget.isUser ? Colors.white : kInk),
                      onPressed: () {
                        _search.clear();
                        setState(() { _searching = false; _query = ''; });
                      },
                    ),
                  ])
                : Row(children: [
                    const SizedBox(width: 4),
                    Text('Chats', style: TextStyle(color: widget.isUser ? Colors.white : kInk, fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: -0.3)),
                    const Spacer(),
                    IconButton(
                      tooltip: 'Search names',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.search, color: widget.isUser ? Colors.white : kInk),
                      onPressed: () => setState(() => _searching = true),
                    ),
                  ]),
          ),
        ),
        Expanded(
          child: RefreshIndicator(
            onRefresh: _load,
            child: shown == null
                ? ListView(children: [
                    Padding(padding: const EdgeInsets.all(32), child: Center(child: _error == null ? const CircularProgressIndicator() : Text(_error!))),
                  ])
                : shown.isEmpty
                    ? ListView(children: [
                        Padding(
                          padding: const EdgeInsets.all(32),
                          child: Text(
                            _threads!.isNotEmpty
                                ? 'No chats match "${_search.text.trim()}".'
                                : widget.isUser
                                    ? 'No chats yet. Open a host on the Call tab and tap the chat button to say hello.\nEach message costs ${formatCoins(kMessageCostPaise)} coins.'
                                    : 'No chats yet. When a user messages you, it shows up here and you can reply free.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: muted),
                          ),
                        ),
                      ])
                    : ListView.separated(
                        itemCount: shown.length,
                        separatorBuilder: (_, __) => const Divider(height: 1, indent: 80),
                        itemBuilder: (_, i) {
                          final t = shown[i];
                          final unread = (t['unread'] ?? 0) as int;
                          return ListTile(
                            leading: ChatAvatar(
                              avatar: ProfileAvatar(baseUrl: widget.api.baseUrl, name: t['name'] as String, url: t['avatar_url'] as String?, radius: 26, female: widget.isUser),
                              bestFriend: t['best_friend'] == true,
                              status: t['status'] as String?, // users only: is this host online?
                            ),
                            title: Text(t['name'] as String, overflow: TextOverflow.ellipsis, style: TextStyle(fontWeight: unread > 0 ? FontWeight.bold : FontWeight.w500)),
                            subtitle: Text(t['last_body'] as String, maxLines: 1, overflow: TextOverflow.ellipsis),
                            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                              Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
                                Text(_ago(t['last_at'] as String?), style: TextStyle(color: muted, fontSize: 12)),
                                const SizedBox(height: 4),
                                if (unread > 0)
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                    decoration: BoxDecoration(color: Colors.green.shade600, borderRadius: BorderRadius.circular(10)),
                                    child: Text('$unread', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                                  ),
                              ]),
                              if (!widget.isUser) ...[
                                const SizedBox(width: 6),
                                // hosts: call this user straight from the list
                                IconButton.filled(
                                  style: IconButton.styleFrom(backgroundColor: Colors.green.shade600, foregroundColor: Colors.white),
                                  tooltip: 'Call',
                                  icon: const Icon(Icons.call),
                                  onPressed: () async {
                                    await startHostCall(context, widget.api, t['id'] as String, t['name'] as String);
                                    _load();
                                  },
                                ),
                              ],
                            ]),
                            onTap: () async {
                              await Navigator.of(context).push(MaterialPageRoute(
                                builder: (_) => ChatScreen(api: widget.api, otherId: t['id'] as String, otherName: t['name'] as String, isUser: widget.isUser, onAddCoins: widget.onAddCoins),
                              ));
                              widget.onBalanceChanged?.call();
                              _load();
                            },
                          );
                        },
                      ),
          ),
        ),
      ]),
    );
  }
}

/// One conversation. Polls every 4 seconds while open.
class ChatScreen extends StatefulWidget {
  const ChatScreen({super.key, required this.api, required this.otherId, required this.otherName, required this.isUser, this.onAddCoins});
  final VoidCallback? onAddCoins;
  final Api api;
  final String otherId, otherName;
  final bool isUser;
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final _msgs = <Map<String, dynamic>>[];
  final _input = TextEditingController();
  final _scroll = ScrollController();
  Timer? _timer;
  bool _sending = false, _loaded = false, _pinging = false;
  int? _balance; // paise, users only
  bool _bestFriend = false;
  int _minutes = 0; // minutes of calls together, for the Best Friend banner
  String? _status; // users only: 'online' | 'busy' | 'offline' for this host
  Timer? _infoTimer;
  Map<String, dynamic>? _free; // hosts only: is a free 2-minute call to this user available?
  // Voice message being recorded (tap the mic, tap send). Up to 30 seconds, same price as a text.
  static const _voiceMax = 30;
  final _rec = AudioRecorder();
  bool _recording = false;
  int _recSecs = 0;
  Timer? _recTimer;

  int get _lastId => _msgs.isEmpty ? 0 : int.parse('${_msgs.last['id']}');

  @override
  void initState() {
    super.initState();
    _poll();
    _timer = Timer.periodic(const Duration(seconds: 4), (_) => _poll());
    if (widget.isUser) widget.api.walletBalance().then((b) { if (mounted) setState(() => _balance = b); }).catchError((_) {});
    if (!widget.isUser) _loadFree();
    _loadInfo();
    _infoTimer = Timer.periodic(const Duration(seconds: 15), (_) => _loadInfo()); // keeps the online status fresh
  }

  Future<void> _loadInfo() async {
    try {
      final i = await widget.api.chatInfo(widget.otherId);
      if (mounted) {
        setState(() {
          _bestFriend = i['bestFriend'] == true;
          _minutes = (i['minutes'] as num?)?.toInt() ?? 0;
          _status = i['status'] as String?;
        });
      }
    } catch (_) {}
  }

  Future<void> _loadFree() async {
    try {
      final f = await widget.api.hostFreeStatus(widget.otherId);
      if (mounted) setState(() => _free = f);
    } catch (_) {}
  }

  String _freeText() {
    final f = _free;
    if (f == null) return '';
    // The user's own free call may be switched off entirely, so her giveaway is what usually counts.
    if (f['available'] == true) {
      return 'Free call: your next call to this user is free for ${formatSeconds(f['seconds'])}. You are not paid for it.';
    }
    final gift = f['gift'] as Map?;
    if (gift == null) return '';
    if (gift['available'] == true) {
      return 'You can give this user ${formatSeconds(gift['seconds'])} free, once every 3 hours. '
          'You are not paid for those minutes.';
    }
    final next = DateTime.tryParse((gift['nextAt'] as String?) ?? '')?.toLocal();
    if (next == null) return '';
    final left = next.difference(DateTime.now());
    if (left.isNegative) return '';
    return 'You have used your free minutes. You can give more in ${left.inHours}h ${left.inMinutes % 60}m; '
        'normal rates until then.';
  }

  @override
  void dispose() {
    _timer?.cancel();
    _infoTimer?.cancel();
    _recTimer?.cancel();
    if (_recording) _rec.stop().then((p) { if (p != null) File(p).delete().catchError((_) => File(p)); }).catchError((_) => null);
    _rec.dispose();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _toast(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  void _toBottom() => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.animateTo(_scroll.position.maxScrollExtent, duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      });

  Future<void> _poll() async {
    try {
      final fresh = await widget.api.chatMessages(widget.otherId, after: _lastId);
      if (!mounted) return;
      final known = _msgs.map((m) => m['id']).toSet();
      final add = fresh.where((m) => !known.contains(m['id'])).toList();
      if (add.isNotEmpty || !_loaded) {
        final wasLoaded = _loaded;
        setState(() { _msgs.addAll(add); _loaded = true; });
        if (add.isNotEmpty) _toBottom();
        if (wasLoaded && add.any((m) => m['mine'] != true)) Ringer.instance.message();
      }
      await _pollTicks();
    } catch (_) {}
  }

  // Single tick = sent, double grey = reached their phone, double blue = read
  Future<void> _pollTicks() async {
    if (!_msgs.any((m) => m['mine'] == true && m['tick'] != 'read')) return;
    final t = await widget.api.chatTicks(widget.otherId);
    if (!mounted) return;
    final delivered = (t['deliveredUpTo'] as num?)?.toInt() ?? 0, read = (t['readUpTo'] as num?)?.toInt() ?? 0;
    var changed = false;
    for (final m in _msgs) {
      if (m['mine'] != true) continue;
      final id = int.parse('${m['id']}');
      final tick = id <= read ? 'read' : id <= delivered ? 'delivered' : (m['tick'] ?? 'sent');
      if (tick != m['tick']) { m['tick'] = tick; changed = true; }
    }
    if (changed) setState(() {});
  }

  Future<void> _startVoice() async {
    if (_recording || _sending) return;
    try {
      if (!await _rec.hasPermission()) return _toast('Allow microphone access to send voice messages');
      final path = '${Directory.systemTemp.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
      await _rec.start(const RecordConfig(encoder: AudioEncoder.aacLc, bitRate: 64000, sampleRate: 44100, numChannels: 1), path: path);
      HapticFeedback.mediumImpact();
      setState(() { _recording = true; _recSecs = 0; });
      _recTimer = Timer.periodic(const Duration(seconds: 1), (_) {
        if (!mounted) return;
        setState(() => _recSecs++);
        if (_recSecs >= _voiceMax) _stopVoice(send: true);
      });
    } catch (_) {
      _toast('Could not start recording');
    }
  }

  Future<void> _stopVoice({required bool send}) async {
    if (!_recording) return;
    _recTimer?.cancel();
    final secs = _recSecs;
    String? path;
    try { path = await _rec.stop(); } catch (_) {}
    if (!mounted) return;
    setState(() => _recording = false);
    if (path == null) return;
    final file = File(path);
    if (!send || secs < 1) {
      if (send) _toast('Hold on a little longer: voice messages need at least 1 second');
      file.delete().catchError((_) => file);
      return;
    }
    setState(() => _sending = true);
    try {
      final m = await widget.api.sendVoice(widget.otherId, base64Encode(await file.readAsBytes()), secs);
      if (!mounted) return;
      setState(() {
        if (!_msgs.any((x) => x['id'] == m['id'])) _msgs.add(m);
        if (m['balance'] != null) _balance = m['balance'] as int;
      });
      _toBottom();
    } on ApiException catch (e) {
      _toast(e.message);
    } catch (_) {
      _toast('Network error. Try again.');
    } finally {
      file.delete().catchError((_) => file);
      if (mounted) setState(() => _sending = false);
    }
  }

  Future<void> _gift() async {
    final r = await showGiftSheet(context, widget.api, hostId: widget.otherId, hostName: widget.otherName, onAddCoins: widget.onAddCoins);
    if (r == null || !mounted) return;
    final m = Map<String, dynamic>.from(r['message'] as Map);
    setState(() {
      if (!_msgs.any((x) => x['id'] == m['id'])) _msgs.add(m);
      if (r['balance'] is int) _balance = r['balance'] as int;
    });
    _toBottom();
    _toast('${(r['gift'] as Map)['emoji']} Gift sent to ${widget.otherName}');
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if (text.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      final m = await widget.api.sendMessage(widget.otherId, text);
      if (!mounted) return;
      setState(() {
        if (!_msgs.any((x) => x['id'] == m['id'])) _msgs.add(m);
        if (m['balance'] != null) _balance = m['balance'] as int;
        _input.clear();
      });
      _toBottom();
    } on ApiException catch (e) {
      _toast(e.message);
    } catch (_) {
      _toast('Network error. Try again.');
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  // Hosts: tell this user "<name> is online. Call now!" (in the chat and as a phone notification)
  Future<void> _ping() async {
    if (_pinging) return;
    setState(() => _pinging = true);
    try {
      final m = await widget.api.pingUser(widget.otherId);
      if (!mounted) return;
      setState(() { if (!_msgs.any((x) => x['id'] == m['id'])) _msgs.add(m); });
      _toBottom();
      _toast('Ping sent. ${widget.otherName} will see that you are online.');
    } on ApiException catch (e) {
      _toast(e.message);
    } catch (_) {
      _toast('Network error. Try again.');
    } finally {
      if (mounted) setState(() => _pinging = false);
    }
  }

  Future<void> _report() async {
    final c = TextEditingController();
    final reason = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Report this chat'),
        content: TextField(controller: c, maxLines: 3, maxLength: 500, decoration: const InputDecoration(hintText: 'What happened?')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, c.text.trim()), child: const Text('Report')),
        ],
      ),
    );
    if (reason == null || reason.isEmpty) return;
    try {
      await widget.api.reportChat(widget.otherId, reason);
      _toast('Thanks, our team will review this');
    } on ApiException catch (e) {
      _toast(e.message);
    }
  }

  Future<void> _block() async {
    // Both sides pick a reason: it is sent to the admin team as a report and kept on the block itself,
    // so the admin panel always shows why this person was blocked.
    final reason = await askBlockReason(context, widget.otherName, isUser: widget.isUser);
    if (reason == null) return;
    try {
      try { await widget.api.reportChat(widget.otherId, reason); } catch (_) {} // the block still goes ahead if the report fails
      await widget.api.blockChat(widget.otherId, reason: reason);
      if (mounted) Navigator.of(context).pop();
    } on ApiException catch (e) {
      _toast(e.message);
    }
  }

  /// Host only: ring this user (see startHostCall).
  Future<void> _callUser() async {
    await startHostCall(context, widget.api, widget.otherId, widget.otherName);
    if (mounted) _loadFree();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Text(widget.otherName, overflow: TextOverflow.ellipsis),
          if (widget.isUser && _status != null) StatusLine(status: _status!), // users see if the host is online
        ]),
        actions: [
          if (widget.isUser)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
              child: FilledButton.icon(
                // Like the screenshot: a white "Call Now" pill in the header. Live only while she is online.
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.white,
                  foregroundColor: kRoyal,
                  disabledBackgroundColor: Colors.white54,
                  disabledForegroundColor: Colors.black38,
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                ),
                onPressed: _status == 'online'
                    ? () => startUserCall(context, widget.api, widget.otherId, widget.otherName, onAddCoins: widget.onAddCoins)
                    : null,
                icon: const Icon(Icons.call, size: 18),
                label: Text(_status == 'busy' ? 'Busy' : 'Call Now'),
              ),
            ),
          if (!widget.isUser)
            IconButton(
              tooltip: 'Ping: tell them you are online',
              onPressed: _pinging ? null : _ping,
              icon: const Icon(Icons.notifications_active_outlined),
            ),
          if (!widget.isUser)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: Colors.green.shade600, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 14)),
                onPressed: _callUser,
                icon: const Icon(Icons.call, size: 18),
                label: const Text('Call'),
              ),
            ),
          PopupMenuButton<String>(
            onSelected: (v) => v == 'report' ? _report() : _block(),
            itemBuilder: (_) => widget.isUser
                ? const [
                    PopupMenuItem(value: 'report', child: Text('Report')),
                    PopupMenuItem(value: 'block', child: Text('Block')),
                  ]
                : const [PopupMenuItem(value: 'block', child: Text('Block user'))],
          ),
        ],
      ),
      body: Column(children: [
        if (_bestFriend) BestFriendBanner(name: widget.otherName, minutes: _minutes), // on top of the chat, both apps
        if (!widget.isUser && _freeText().isNotEmpty)
          Container(
            width: double.infinity,
            color: _free?['available'] == true ? Colors.green.shade100 : scheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: Row(children: [
              Icon(Icons.card_giftcard, size: 18, color: _free?['available'] == true ? Colors.green.shade800 : scheme.onSurfaceVariant),
              const SizedBox(width: 8),
              Expanded(
                child: Text(_freeText(),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(color: _free?['available'] == true ? Colors.green.shade900 : scheme.onSurfaceVariant)),
              ),
            ]),
          ),
        if (widget.isUser)
          Container(
            width: double.infinity,
            color: scheme.surfaceContainerHighest,
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Text(
              '${formatCoins(kMessageCostPaise)} coins per message${_balance == null ? '' : '  ·  Balance ${formatCoins(_balance!)} coins'}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        Expanded(
          child: !_loaded
              ? const Center(child: CircularProgressIndicator())
              : _msgs.isEmpty
                  ? const Center(child: Text('Say hello 👋'))
                  : ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.all(12),
                      itemCount: _msgs.length,
                      itemBuilder: (_, i) {
                        final m = _msgs[i];
                        final mine = m['mine'] == true;
                        if (m['gift_key'] != null) {
                          final body = (m['body'] as String).split(' ');
                          return Align(
                            alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                            child: GiftBubble(emoji: body.first, name: body.skip(1).join(' '), mine: mine),
                          );
                        }
                        if (m['kind'] == 'host_online') {
                          return HostOnlineNotice(
                            text: m['body'] as String,
                            at: DateTime.tryParse((m['created_at'] as String?) ?? '')?.toLocal(),
                            // Only a user can call this host; a host who somehow receives her own
                            // notice (shouldn't happen server-side) just sees it, not a call button.
                            onTap: widget.isUser ? () => startUserCall(context, widget.api, widget.otherId, widget.otherName, onAddCoins: widget.onAddCoins) : null,
                          );
                        }
                        final fg = mine ? scheme.onPrimary : scheme.onSurface;
                        final meta = Row(mainAxisSize: MainAxisSize.min, children: [
                          if (DateTime.tryParse((m['created_at'] as String?) ?? '') case final t?)
                            Text(_clock(t.toLocal()), style: TextStyle(fontSize: 11, color: fg.withOpacity(0.65))),
                          if (mine) ...[const SizedBox(width: 3), MessageTicks(tick: m['tick'] as String?, color: fg)],
                        ]);
                        return Align(
                          alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
                          child: Container(
                            margin: const EdgeInsets.symmetric(vertical: 3),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                            constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.75),
                            decoration: BoxDecoration(
                              color: mine ? scheme.primary : scheme.surfaceContainerHighest,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: m['kind'] == 'voice'
                                ? Column(crossAxisAlignment: CrossAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                                    VoiceBubble(
                                      key: ValueKey('voice-${m['id']}'),
                                      load: () => widget.api.voiceBytes(widget.otherId, int.parse('${m['id']}')),
                                      seed: int.parse('${m['id']}'),
                                      seconds: (m['audio_secs'] as num?)?.toInt() ?? 0,
                                      color: fg,
                                    ),
                                    meta,
                                  ])
                                : Wrap(
                                    alignment: WrapAlignment.end,
                                    crossAxisAlignment: WrapCrossAlignment.end,
                                    spacing: 8,
                                    children: [
                                      Text(m['body'] as String, style: TextStyle(color: fg)),
                                      meta,
                                    ],
                                  ),
                          ),
                        );
                      },
                    ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 8, 8),
            child: _recording
                ? Row(children: [
                    IconButton(onPressed: () => _stopVoice(send: false), tooltip: 'Cancel', icon: const Icon(Icons.delete_outline)),
                    const SizedBox(width: 4),
                    const Icon(Icons.fiber_manual_record, color: Colors.red, size: 14),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text('Recording  0:${_recSecs.toString().padLeft(2, '0')} / 0:$_voiceMax',
                          style: const TextStyle(fontWeight: FontWeight.w600, fontFeatures: [FontFeature.tabularFigures()])),
                    ),
                    IconButton.filled(onPressed: () => _stopVoice(send: true), tooltip: 'Send voice message', icon: const Icon(Icons.send)),
                  ])
                : Row(children: [
              Expanded(
                child: TextField(
                  controller: _input,
                  minLines: 1,
                  maxLines: 4,
                  maxLength: 500,
                  textCapitalization: TextCapitalization.sentences,
                  decoration: InputDecoration(
                    hintText: 'Message',
                    counterText: '',
                    suffixIcon: widget.isUser ? IconButton(onPressed: _gift, tooltip: 'Send a gift', icon: const Icon(Icons.card_giftcard, color: kRoyal)) : null,
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(24)),
                    contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              // Empty box: the button records a voice message. Typed text: it sends the text.
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _input,
                builder: (_, v, __) => v.text.trim().isEmpty
                    ? IconButton.filled(onPressed: _sending ? null : _startVoice, tooltip: 'Record a voice message (up to 30 s)', icon: const Icon(Icons.mic))
                    : IconButton.filled(onPressed: _sending ? null : _send, tooltip: 'Send', icon: const Icon(Icons.send)),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

/// Chat-list avatar: a "BEST FRIEND" tag across the bottom (45+ minutes of calls together)
/// and, in the user app, a dot showing whether the host is online (green), busy (orange) or offline (grey).
class ChatAvatar extends StatelessWidget {
  const ChatAvatar({super.key, required this.avatar, this.bestFriend = false, this.status});
  final Widget avatar;
  final bool bestFriend;
  final String? status;
  @override
  Widget build(BuildContext context) => SizedBox(
        width: 60,
        height: 60,
        child: Stack(clipBehavior: Clip.none, alignment: Alignment.center, children: [
          avatar,
          if (status != null)
            Positioned(
              right: 4,
              top: 4,
              child: Container(
                width: 14,
                height: 14,
                decoration: BoxDecoration(
                  color: hostStatusColor(status!),
                  shape: BoxShape.circle,
                  border: Border.all(color: Colors.white, width: 2),
                ),
              ),
            ),
          if (bestFriend)
            Positioned(
              bottom: -2,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: const Color(0xFFE0A800),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: Colors.white, width: 1),
                ),
                child: const Text('BEST FRIEND',
                    style: TextStyle(fontSize: 8, fontWeight: FontWeight.w800, color: Colors.white, letterSpacing: 0.3)),
              ),
            ),
        ]),
      );
}

Color hostStatusColor(String status) => status == 'online'
    ? Colors.green.shade600
    : status == 'busy'
        ? Colors.orange.shade700
        : Colors.grey.shade500;

/// "● Online" / "● Busy" / "● Offline" under the host's name at the top of the chat (user app).
class StatusLine extends StatelessWidget {
  const StatusLine({super.key, required this.status});
  final String status;
  @override
  Widget build(BuildContext context) {
    final label = status == 'online' ? 'Online' : status == 'busy' ? 'Busy on a call' : 'Offline';
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Container(width: 8, height: 8, decoration: BoxDecoration(color: hostStatusColor(status), shape: BoxShape.circle)),
      const SizedBox(width: 5),
      Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500)),
    ]);
  }
}

/// "🔔 <host> is online. Call now!" — dropped into the chat timeline itself (see backend
/// chatnotice.js) so a user who opens the thread later still sees the host was free to call.
/// Centered and bell-styled so it reads as a system nudge, not a message from either side.
/// Tappable in the user app: taps straight into the same call flow as the host card.
class HostOnlineNotice extends StatelessWidget {
  const HostOnlineNotice({super.key, required this.text, this.at, this.onTap});
  final String text;
  final DateTime? at;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Center(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Material(
              color: Colors.white,
              elevation: 1,
              borderRadius: BorderRadius.circular(20),
              child: InkWell(
                onTap: onTap,
                borderRadius: BorderRadius.circular(20),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.notifications_active, size: 16, color: kRoyal),
                    const SizedBox(width: 8),
                    Flexible(
                      child: Text(text,
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Colors.black87)),
                    ),
                  ]),
                ),
              ),
            ),
            if (at != null)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: Text(_clock(at!), style: TextStyle(fontSize: 11, color: Colors.grey.shade600)),
              ),
          ]),
        ),
      );
}

String _clock(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// Gold strip at the top of the chat once the two of them have talked 45+ minutes. Shown in both apps.
class BestFriendBanner extends StatelessWidget {
  const BestFriendBanner({super.key, required this.name, required this.minutes});
  final String name;
  final int minutes;
  @override
  Widget build(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        decoration: const BoxDecoration(
          gradient: LinearGradient(colors: [Color(0xFFFFE9A8), Color(0xFFFFF6DA)]),
          border: Border(bottom: BorderSide(color: Color(0xFFE0A800))),
        ),
        child: Row(children: [
          const BestFriendBadge(),
          const SizedBox(width: 10),
          Expanded(
            child: Text('You and $name have talked $minutes minutes',
                maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF8A5A00))),
          ),
        ]),
      );
}

/// Small gold "Best Friend" badge, shown once a user and a host have talked 45+ minutes on calls.
class BestFriendBadge extends StatelessWidget {
  const BestFriendBadge({super.key});
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(color: const Color(0xFFFFF1CC), borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFE0A800))),
        child: const Text('❤ Best Friend', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF8A5A00))),
      );
}


/// Ticks on my own messages: one grey tick = sent, two grey = reached their phone, two blue = read.
class MessageTicks extends StatelessWidget {
  const MessageTicks({super.key, required this.tick, required this.color});
  final String? tick;
  final Color color;
  @override
  Widget build(BuildContext context) {
    final t = tick ?? 'sent';
    return Icon(
      t == 'sent' ? Icons.done : Icons.done_all,
      size: 15,
      color: t == 'read' ? const Color(0xFF4FC3F7) : color.withOpacity(0.7),
      semanticLabel: t == 'read' ? 'Read' : t == 'delivered' ? 'Delivered' : 'Sent',
    );
  }
}

/// A voice message: play / pause, a waveform that fills as it plays, and the length.
/// The audio is fetched on the first tap. The bar heights are a pattern made from [seed], not the real loudness.
class VoiceBubble extends StatefulWidget {
  const VoiceBubble({super.key, required this.load, required this.seconds, required this.color, this.seed = 0});
  final Future<List<int>> Function() load;
  final int seconds, seed;
  final Color color;
  @override
  State<VoiceBubble> createState() => _VoiceBubbleState();
}

class _VoiceBubbleState extends State<VoiceBubble> {
  final _player = AudioPlayer();
  File? _file; // the downloaded recording: Android plays a file more reliably than bytes in memory
  bool _loading = false, _playing = false;
  Duration _pos = Duration.zero;
  final _subs = <StreamSubscription>[];

  @override
  void initState() {
    super.initState();
    _subs.add(_player.onPositionChanged.listen((p) { if (mounted) setState(() => _pos = p); }));
    _subs.add(_player.onPlayerComplete.listen((_) { if (mounted) setState(() { _playing = false; _pos = Duration.zero; }); }));
  }

  @override
  void dispose() {
    for (final s in _subs) { s.cancel(); }
    _player.dispose();
    final f = _file;
    if (f != null) f.delete().catchError((_) => f);
    super.dispose();
  }

  Future<void> _toggle() async {
    if (_playing) {
      await _player.pause();
      if (mounted) setState(() => _playing = false);
      return;
    }
    try {
      var file = _file;
      if (file == null) {
        setState(() => _loading = true);
        final bytes = await widget.load();
        if (!mounted) return;
        file = File('${Directory.systemTemp.path}/play_${widget.seed}_${identityHashCode(this)}.m4a');
        await file.writeAsBytes(bytes, flush: true);
        _file = file;
      }
      if (_pos > Duration.zero) {
        await _player.resume();
      } else {
        await _player.play(DeviceFileSource(file.path));
      }
      if (mounted) setState(() { _playing = true; _loading = false; });
    } catch (_) {
      if (mounted) {
        setState(() => _loading = false);
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Could not play this voice message')));
      }
    }
  }

  String _fmt(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final total = widget.seconds <= 0 ? 1 : widget.seconds;
    final shown = _playing || _pos > Duration.zero ? _pos.inSeconds : widget.seconds;
    final played = (_pos.inMilliseconds / (total * 1000)).clamp(0.0, 1.0);
    return SizedBox(
      width: 230,
      child: Row(children: [
        SizedBox(
          width: 40,
          height: 40,
          child: IconButton(
            padding: EdgeInsets.zero,
            style: IconButton.styleFrom(backgroundColor: widget.color.withOpacity(0.16)),
            onPressed: _loading ? null : _toggle,
            tooltip: _playing ? 'Pause' : 'Play voice message',
            icon: _loading
                ? SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: widget.color))
                : Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: widget.color, size: 28),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            SizedBox(height: 30, width: double.infinity, child: CustomPaint(painter: _WavePainter(widget.seed, played, widget.color))),
            Text(_fmt(shown), style: TextStyle(fontSize: 11, color: widget.color.withOpacity(0.75), fontFeatures: const [FontFeature.tabularFigures()])),
          ]),
        ),
      ]),
    );
  }
}

/// Rounded bars; the part already played is solid, the rest faded.
class _WavePainter extends CustomPainter {
  _WavePainter(this.seed, this.played, this.color);
  final int seed;
  final double played;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const bar = 3.0, gap = 2.0;
    final count = ((size.width + gap) / (bar + gap)).floor();
    var n = (seed * 7919 + 104729) % 2147483647;
    final paint = Paint()
      ..strokeWidth = bar
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < count; i++) {
      n = (n * 48271) % 2147483647;
      final h = 4 + (n % 1000) / 1000 * (size.height - 8);
      final x = i * (bar + gap) + bar / 2;
      paint.color = (i + 0.5) / count <= played ? color : color.withOpacity(0.35);
      canvas.drawLine(Offset(x, (size.height - h) / 2), Offset(x, (size.height + h) / 2), paint);
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) => old.played != played || old.color != color || old.seed != seed;
}
