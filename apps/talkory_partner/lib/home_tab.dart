import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:talkory_core/talkory_core.dart';
import 'app_lock.dart';
import 'earnings_screen.dart';
import 'intro_screen.dart';
import 'contract_screen.dart';
import 'kyc_screen.dart';
import 'leaderboard.dart';

String _rs(num paise) => '₹${(paise / 100).toStringAsFixed(2)}';

class HomeTab extends StatefulWidget {
  const HomeTab({super.key, required this.api, required this.onLogout});
  final Api api;
  final VoidCallback onLogout;
  @override
  State<HomeTab> createState() => _HomeTabState();
}

class _HomeTabState extends State<HomeTab> {
  Map<String, dynamic>? _profile, _earn;
  String _status = 'offline'; // 'online' | 'busy' | 'offline'
  Map<String, dynamic>? _ot; // today's online time vs the daily minimum
  Map<String, dynamic>? _wt; // this week's call hours and Paradise level
  Map<String, dynamic>? _lb; // weekly leaderboard
  Map<String, dynamic>? _offer; // new-user first-call bonus
  bool _needsBackground = false; // phone may delay incoming calls (battery saving)
  Timer? _otTimer;

  @override
  void initState() {
    super.initState();
    _load();
    AppLock.statusChanged.addListener(_load);
    _checkBackground();
    BackgroundRun.askMicrophone(); // ask once now, so accepting a call never stops at a permission dialog
    _otTimer = Timer.periodic(const Duration(minutes: 1), (_) => _loadOnline());
  }

  @override
  void dispose() {
    AppLock.statusChanged.removeListener(_load);
    _otTimer?.cancel();
    super.dispose();
  }

  Future<void> _loadOnline() async {
    try {
      final f = await widget.api.firstCallOffer();
      if (mounted) setState(() => _offer = f);
    } catch (_) {} // older server: no offer card
    try {
      final o = await widget.api.onlineToday();
      if (mounted) setState(() => _ot = o);
    } catch (_) {}
    try {
      final w = await widget.api.weeklyTier();
      if (mounted) setState(() => _wt = w);
    } catch (_) {}
    try { // live: "Earned today" and the leaderboard refresh every minute
      final e = await widget.api.partnerEarnings();
      final lb = await widget.api.leaderboard();
      if (mounted) setState(() { _earn = e; _lb = lb; });
    } catch (_) {}
  }

  Future<void> _checkBackground() async {
    final n = await BackgroundRun.needed();
    if (mounted) setState(() => _needsBackground = n);
  }

  Future<void> _allowBackground() async {
    final ok = await BackgroundRun.request();
    if (!mounted) return;
    setState(() => _needsBackground = !ok);
    _snack(ok
        ? 'Done. Calls will reach you even when the app is closed.'
        : 'Not allowed yet. Calls may arrive late when the app is closed.');
  }

  /// Card asking the host to let the app run in the background, so incoming calls ring on time.
  Widget _backgroundCard() => SoftCard(
        color: const Color(0xFFFFF3CD),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Row(children: [
              Icon(Icons.notifications_active_outlined, color: Colors.black87),
              SizedBox(width: 8),
              Expanded(child: TrText('Get calls on time', style: TextStyle(fontWeight: FontWeight.w800, color: Colors.black87))),
            ]),
            const SizedBox(height: 6),
            const Text(
                'Your phone is saving battery on Talkory Partner, so calls can ring late or not at all when the app is closed. Allow it to run in the background.',
                style: TextStyle(color: Colors.black87, fontSize: 13)),
            const SizedBox(height: 4),
            const Text('On Xiaomi, Vivo, Oppo and Realme phones, also turn on Autostart for Talkory Partner in Settings.',
                style: TextStyle(color: Colors.black54, fontSize: 12)),
            const SizedBox(height: 10),
            FilledButton(onPressed: _allowBackground, child: const TrText('Allow background')),
          ]),
        ),
      );

  void _snack(String m) {
    if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(m)));
  }

  bool _contractAsked = false; // open the agreement automatically once per app start

  Future<void> _load() async {
    try {
      final p = await widget.api.myProfile();
      final e = await widget.api.partnerEarnings();
      _loadOnline();
      if (p['kyc'] == 'approved') {
        try {
          final c = await widget.api.partnerContract();
          if (mounted) setState(() => _contractSigned = c['signed'] == true);
          if (mounted && c['signed'] != true && !_contractAsked) {
            _contractAsked = true;
            _openContract();
          }
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _profile = p;
          _earn = e;
          _status = (p['status'] as String?) ?? (p['isOnline'] == true ? 'online' : 'offline');
        });
      }
    } on ApiException catch (e) {
      if (e.status == 401) widget.onLogout();
    } catch (_) {}
  }

  bool _contractSigned = true;

  Future<void> _openContract() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ContractScreen(api: widget.api)));
    _load();
  }

  Future<void> _setStatus(String value) async {
    try {
      await widget.api.setStatus(value);
      setState(() => _status = value);
    } on ApiException catch (e) {
      if (e.status == 401) return widget.onLogout();
      _snack(e.message);
    } catch (_) {
      _snack('Network error. Try again.');
    }
  }

  Widget _stat(String label, String value, IconData icon) => Expanded(
        child: SoftCard(
          margin: const EdgeInsets.fromLTRB(6, 6, 6, 6),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(icon, color: Theme.of(context).colorScheme.primary),
              const SizedBox(height: 10),
              Text(value, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: kInk)),
              const SizedBox(height: 2),
              Text(tr(label), style: const TextStyle(fontSize: 12, color: Colors.black54)),
            ]),
          ),
        ),
      );

  /// Weekly Paradise level from call hours (Monday to Sunday).
  Widget _tierCard() {
    final w = _wt!;
    final cur = Map<String, dynamic>.from(w['tier'] as Map);
    final next = w['next'] == null ? null : Map<String, dynamic>.from(w['next'] as Map);
    final last = Map<String, dynamic>.from(w['lastWeek'] as Map);
    final lastTier = Map<String, dynamic>.from(last['tier'] as Map);
    final secs = (w['seconds'] as num).toInt();
    final style = tierStyle(cur['key'] as String?);
    final goalHours = next == null ? (cur['minHours'] as num).toInt() : (next['minHours'] as num).toInt();
    final double progress = goalHours == 0 ? 1.0 : (secs / (goalHours * 3600)).clamp(0.0, 1.0).toDouble();
    return SoftCard(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: TrText('This week on calls', style: const TextStyle(fontWeight: FontWeight.w700, color: kInk))),
            TierChip(tier: cur['key'] as String?, name: cur['name'] as String?, small: false),
          ]),
          const SizedBox(height: 8),
          Text(tierHours(secs), style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: style.color)),
          const SizedBox(height: 6),
          ClipRRect(borderRadius: BorderRadius.circular(6), child: LinearProgressIndicator(value: progress, minHeight: 8, color: style.color, backgroundColor: style.color.withAlpha(38))),
          const SizedBox(height: 8),
          Text(
            next == null
                ? 'You are at the top level this week. Keep it up!'
                : '${tierHours((next['secondsToGo'] as num).toInt())} more on calls to reach ${next['name']}.',
            style: const TextStyle(color: Colors.black54, fontSize: 12),
          ),
          const SizedBox(height: 2),
          Text('Last week: ${tierHours((last['seconds'] as num).toInt())} · ${lastTier['name']}. Levels restart every Monday.',
              style: const TextStyle(color: Colors.black45, fontSize: 11)),
        ]),
      ),
    );
  }

  /// Daily goal: be Online for 4 hours. Shows progress and what a shortfall costs.
  Widget _onlineGoalCard() {
    final done = (_ot!['seconds'] as num).toInt();
    final need = (_ot!['requiredSeconds'] as num).toInt();
    final block = (_ot!['blockMinutes'] as num).toInt();
    final pen = (_ot!['penaltyPaise'] as num).toInt();
    String hm(int sec) {
      final h = sec ~/ 3600, m = (sec % 3600) ~/ 60;
      return h > 0 ? '${h}h ${m}m' : '${m}m';
    }

    final met = done >= need;
    return SoftCard(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Icon(met ? Icons.check_circle : Icons.schedule, color: met ? Colors.green : kRoyal, size: 20),
            const SizedBox(width: 8),
            Expanded(child: Text("Today's online time", style: const TextStyle(fontWeight: FontWeight.w700, color: kInk))),
            Text('${hm(done)} / ${hm(need)}', style: const TextStyle(fontWeight: FontWeight.w700)),
          ]),
          const SizedBox(height: 8),
          ClipRRect(borderRadius: BorderRadius.circular(6), child: LinearProgressIndicator(value: (done / need).clamp(0.0, 1.0), minHeight: 8, color: met ? Colors.green : kRoyal)),
          const SizedBox(height: 8),
          Text(
            met
                ? 'Daily goal done. Thank you!'
                : 'Stay Online for ${hm(need)} every day. For each $block minutes short, ${_rs(pen)} is deducted from your earnings at midnight. Time counts only while the app is open on your screen and you are Online. Busy, Offline, minimised or locked time does not count.',
            style: const TextStyle(color: Colors.black54, fontSize: 12),
          ),
        ]),
      ),
    );
  }

  /// New-user offer: the host who calls a new user first earns a bonus once he buys coins (backend firstcall.js).
  Widget _offerCard() {
    final o = _offer!;
    final days = (o['payWithinDays'] as num?) ?? 7;
    return SoftCard(
      color: const Color(0xFFFFF4D6),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('🎁', style: TextStyle(fontSize: 26)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('New user offer: ₹${o['rupees']} bonus', style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15, color: kInk)),
              const SizedBox(height: 3),
              Text(
                'Be the first to call a new user (your free 2-minute call counts). '
                'When he buys coins within $days days, you earn ₹${o['rupees']} (${o['coins']} coins). '
                'Look for the NEW tag in Users online on the Calls tab.',
                style: const TextStyle(fontSize: 13, color: Colors.black87),
              ),
            ]),
          ),
        ]),
      ),
    );
  }

  /// Voice intro on the Home page (it used to be only in Profile). The button changes with the review state.
  Widget _introCard() {
    final st = _profile?['introStatus'] as String?;
    final (sub, action) = switch (st) {
      'approved' => ('Live: users can play it on your card', 'Re-record'),
      'pending' => ('Being reviewed', 'Open'),
      'rejected' => ('Not approved: record it again', 'Record again'),
      _ => ('Record a short hello for your card', 'Record'),
    };
    return SoftCard(
      child: InkWell(
        onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => IntroScreen(api: widget.api))).then((_) => _load()),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          child: Row(children: [
            Container(
              width: 38,
              height: 38,
              decoration: const BoxDecoration(color: Color(0xFFEFE9FB), shape: BoxShape.circle),
              child: const Icon(Icons.mic_none, color: kRoyal, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                const TrText('Voice intro', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15, color: kInk)),
                Text(sub, style: TextStyle(fontSize: 13, color: st == 'rejected' ? Colors.red.shade700 : Colors.black54)),
              ]),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(color: st == 'pending' ? const Color(0xFFEFE9FB) : kRoyal, borderRadius: BorderRadius.circular(999)),
              child: Text(action, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: st == 'pending' ? kRoyal : Colors.white)),
            ),
          ]),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final name = (_profile?['displayName'] as String?) ?? '';
    final kyc = _profile?['kyc'] as String?;
    final scheme = Theme.of(context).colorScheme;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.dark,
      child: RefreshIndicator(
        onRefresh: _load,
        edgeOffset: 50,
        child: ListView(
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            // One slim bar instead of the tall gradient header, so the online switch is the first thing she sees.
            Container(
              color: Colors.white,
              padding: EdgeInsets.fromLTRB(14, MediaQuery.of(context).padding.top + 8, 14, 8),
              child: Row(children: [
                const LogoBadge(size: 30),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(name.isEmpty ? 'Talkory Partner' : 'Hi, $name',
                      maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: kInk, fontSize: 19, fontWeight: FontWeight.w800, letterSpacing: -0.3)),
                ),
                ProfileAvatar(baseUrl: widget.api.baseUrl, name: name, url: _profile?['avatarUrl'] as String?, radius: 17, ring: kGold),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: SoftCard(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 14, 14, 12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Icon(_status == 'online' ? Icons.wifi_tethering : _status == 'busy' ? Icons.do_not_disturb_on_outlined : Icons.wifi_tethering_off,
                          color: _status == 'online' ? Colors.green : _status == 'busy' ? Colors.orange : Colors.grey),
                      const SizedBox(width: 10),
                      Text(tr(_status == 'online' ? 'You are online' : _status == 'busy' ? 'You are busy' : 'You are offline'),
                          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16, color: kInk)),
                    ]),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: SegmentedButton<String>(
                        showSelectedIcon: false,
                        segments: const [
                          ButtonSegment(value: 'online', label: TrText('Online')),
                          ButtonSegment(value: 'busy', label: TrText('Busy')),
                          ButtonSegment(value: 'offline', label: TrText('Offline')),
                        ],
                        selected: {_status},
                        onSelectionChanged: (v) => _setStatus(v.first),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      tr(_status == 'online'
                          ? 'Incoming calls will ring even if the app is closed'
                          : _status == 'busy'
                              ? 'Shown as Busy: users can see you but cannot call'
                              : 'Go online to start receiving calls'),
                      style: const TextStyle(color: Colors.black54, fontSize: 13),
                    ),
                  ]),
                ),
              ),
            ),
            if (_profile != null) _introCard(),
            if (_offer?['enabled'] == true && kyc == 'approved') _offerCard(),
            if (kyc == 'approved' && !_contractSigned)
              SoftCard(
                color: const Color(0xFFFFF3CD),
                child: ListTile(
                  leading: const Icon(Icons.draw_outlined, color: Colors.black87),
                  title: const TrText('Sign your agreement', style: TextStyle(color: Colors.black87, fontWeight: FontWeight.w700)),
                  subtitle: const TrText('Required before you can go online', style: TextStyle(color: Colors.black87)),
                  trailing: const Icon(Icons.chevron_right, color: Colors.black87),
                  onTap: _openContract,
                ),
              ),
            if (_needsBackground && kyc == 'approved') _backgroundCard(),
            if (_ot != null && _ot!['enabled'] == true && kyc == 'approved') _onlineGoalCard(),
            if (_wt != null && kyc == 'approved') _tierCard(),
            if (_lb != null && kyc == 'approved') LeaderboardCard(api: widget.api, data: _lb!),
            if (kyc != null && kyc != 'approved')
              SoftCard(
                color: const Color(0xFFFFF3CD),
                child: ListTile(
                  leading: const Icon(Icons.verified_user_outlined, color: Colors.black87),
                  title: const TrText('Complete verification', style: TextStyle(color: Colors.black87, fontWeight: FontWeight.w700)),
                  subtitle: const TrText('Required before you can go online', style: TextStyle(color: Colors.black87)),
                  trailing: const Icon(Icons.chevron_right, color: Colors.black87),
                  onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => KycScreen(api: widget.api))).then((_) => _load()),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Row(children: [
                _stat('Earned today', _earn == null ? '—' : _rs(_earn!['today']), Icons.trending_up),
                _stat('Balance', _earn == null ? '—' : _rs(_earn!['balance']), Icons.account_balance_wallet_outlined),
              ]),
            ),
            SoftCard(
              child: ListTile(
                leading: CircleAvatar(backgroundColor: scheme.primaryContainer, child: Icon(Icons.payments_outlined, color: scheme.primary)),
                title: const TrText('Earnings & payouts', style: TextStyle(fontWeight: FontWeight.w700, color: kInk)),
                subtitle: const TrText('Balance, call history, withdrawals'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => EarningsScreen(api: widget.api))).then((_) => _load()),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
