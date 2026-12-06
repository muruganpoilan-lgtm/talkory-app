import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:talkory_core/talkory_core.dart';
import 'app_lock.dart';
import 'earnings_screen.dart';
import 'contract_screen.dart';
import 'kyc_screen.dart';
import 'leaderboard.dart';

String _rs(num paise) => '₹${(paise / 100).toStringAsFixed(2)}';

// Dark-purple palette for the host home screen.
const _pInk = Color(0xFF1A1340);
const _pSoft = Color(0xFFF5F1FC);
const _pCard = Color(0xFFF5F1FC);
const _pTrack = Color(0xFFE8E0F5);
const _pBorder = Color(0xFFD4C8F0);
const _pGray = Color(0xFF6B5DA0);
const _pGoldDark = Color(0xFF8A6414);
const _pBlue = Color(0xFF4A3B8F);

String _hmCompact(int sec) {
  final h = sec ~/ 3600, m = (sec % 3600) ~/ 60;
  return h > 0 ? '${h}h${m.toString().padLeft(2, '0')}m' : '${m}m';
}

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

  void _showSheet(Widget child) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (_) => SafeArea(child: SingleChildScrollView(padding: const EdgeInsets.fromLTRB(0, 12, 0, 16), child: child)),
    );
  }

  Widget _circleTile({required String label, required Widget child, required VoidCallback onTap}) {
    return SizedBox(
      width: 96,
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Material(
          color: _pCard,
          shape: const CircleBorder(side: BorderSide(color: _pBorder)),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onTap,
            child: SizedBox(width: 76, height: 76, child: Center(child: child)),
          ),
        ),
        const SizedBox(height: 6),
        Text(tr(label), textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: _pInk)),
      ]),
    );
  }

  /// Three round shortcuts: new-user bonus, weekly leaderboard (middle), earnings and payouts.
  Widget _circleRow(String? kyc) {
    final tiles = <Widget>[];
    if (_offer?['enabled'] == true && kyc == 'approved') {
      tiles.add(_circleTile(
        label: 'New user bonus',
        onTap: () => _showSheet(_offerCard()),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('🎁', style: TextStyle(fontSize: 22)),
          Text('₹${_offer!['rupees']}', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: _pInk)),
        ]),
      ));
    }
    if (_lb != null && kyc == 'approved') {
      final rank = (_lb!['me'] as Map)['rank'];
      tiles.add(_circleTile(
        label: 'Weekly leaderboard',
        onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => LeaderboardScreen(api: widget.api))),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('🏆', style: TextStyle(fontSize: 22)),
          Text(rank == null ? '—' : '#$rank', style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w800, color: _pInk)),
        ]),
      ));
    }
    tiles.add(_circleTile(
      label: 'Earnings & payouts',
      onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => EarningsScreen(api: widget.api))).then((_) => _load()),
      child: const Icon(Icons.payments_outlined, size: 30, color: kRoyal),
    ));
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
      child: Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, crossAxisAlignment: CrossAxisAlignment.start, children: tiles),
    );
  }

  Widget _statusSeg(String value, String label, Color dot) {
    final on = _status == value;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _setStatus(value),
        child: Container(
          height: 44,
          decoration: BoxDecoration(
            color: on ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
            boxShadow: on ? const [BoxShadow(color: Color(0x2E1B1740), blurRadius: 4, offset: Offset(0, 1))] : null,
          ),
          alignment: Alignment.center,
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Container(width: 9, height: 9, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
            const SizedBox(width: 8),
            Text(tr(label), style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: on ? _pInk : _pGray)),
          ]),
        ),
      ),
    );
  }

  /// This week's call hours (left), earned today and balance (middle), today's online time (right).
  Widget _trioRow() {
    final wSecs = (_wt?['seconds'] as num?)?.toInt() ?? 0;
    var goalH = 1;
    if (_wt != null) {
      final next = _wt!['next'] as Map?;
      final cur = _wt!['tier'] as Map;
      goalH = ((next == null ? cur['minHours'] : next['minHours']) as num).toInt();
      if (goalH <= 0) goalH = 1;
    }
    final oSecs = (_ot?['seconds'] as num?)?.toInt() ?? 0;
    final oNeed = (_ot?['requiredSeconds'] as num?)?.toInt() ?? 14400;
    return IntrinsicHeight(
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
          flex: 10,
          child: _ringCard(
            value: wSecs / (goalH * 3600),
            color: _pBlue,
            center: '${(wSecs / 3600).toStringAsFixed(1)}h',
            centerSize: 12,
            title: 'This week',
            sub: _wt == null ? '' : 'of ${goalH}h',
            subColor: _pGray,
            onTap: _wt == null ? null : () => _showSheet(_tierCard()),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 13,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: _pBorder)),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(tr('Earned today'), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _pGray)),
              const SizedBox(height: 2),
              Text(_earn == null ? '—' : _rs(_earn!['today']), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: _pInk)),
              const SizedBox(height: 10),
              Text(tr('Balance'), style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: _pGray)),
              const SizedBox(height: 2),
              Text(_earn == null ? '—' : _rs(_earn!['balance']), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: _pInk)),
            ]),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          flex: 10,
          child: _ringCard(
            value: oSecs / oNeed,
            color: kGold,
            center: _hmCompact(oSecs),
            centerSize: 10,
            title: 'Online today',
            sub: 'goal ${_hmCompact(oNeed)}',
            subColor: _pGoldDark,
            onTap: (_ot == null || _ot!['enabled'] != true) ? null : () => _showSheet(_onlineGoalCard()),
          ),
        ),
      ]),
    );
  }

  Widget _ringCard({
    required double value,
    required Color color,
    required String center,
    required double centerSize,
    required String title,
    required String sub,
    required Color subColor,
    VoidCallback? onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      decoration: BoxDecoration(color: _pCard, borderRadius: BorderRadius.circular(16)),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
        SizedBox(
          width: 52,
          height: 52,
          child: CustomPaint(
            painter: _RingPainter(value.clamp(0.0, 1.0).toDouble(), color),
            child: Center(child: Text(center, style: TextStyle(fontSize: centerSize, fontWeight: FontWeight.w800, color: _pInk))),
          ),
        ),
        const SizedBox(height: 4),
        Text(tr(title), textAlign: TextAlign.center, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: _pInk)),
        Text(sub, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor)),
      ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final name = (_profile?['displayName'] as String?) ?? '';
    final kyc = _profile?['kyc'] as String?;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.dark,
      child: RefreshIndicator(
        onRefresh: _load,
        edgeOffset: 50,
        child: ListView(
          padding: const EdgeInsets.only(bottom: 16),
          children: [
            // Header: photo, name and weekly level.
            Container(
              color: Colors.white,
              padding: EdgeInsets.fromLTRB(20, MediaQuery.of(context).padding.top + 12, 20, 8),
              child: Row(children: [
                ProfileAvatar(baseUrl: widget.api.baseUrl, name: name, url: _profile?['avatarUrl'] as String?, radius: 23, ring: kGold),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(name.isEmpty ? 'Talkory Partner' : name,
                        maxLines: 1, overflow: TextOverflow.ellipsis,
                        style: const TextStyle(color: _pInk, fontSize: 18, fontWeight: FontWeight.w800)),
                    if (_wt != null && kyc == 'approved') ...[
                      const SizedBox(height: 4),
                      TierChip(tier: (_wt!['tier'] as Map)['key'] as String?, name: (_wt!['tier'] as Map)['name'] as String?, small: true),
                    ],
                  ]),
                ),
              ]),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 0),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(color: _pSoft, borderRadius: BorderRadius.circular(16)),
                  child: Row(children: [
                    _statusSeg('online', 'Online', Colors.green),
                    const SizedBox(width: 4),
                    _statusSeg('busy', 'Busy', const Color(0xFFD97706)),
                    const SizedBox(width: 4),
                    _statusSeg('offline', 'Offline', const Color(0xFF6B6785)),
                  ]),
                ),
                const SizedBox(height: 8),
                Text(
                  tr(_status == 'online'
                      ? 'Incoming calls will ring even if the app is closed'
                      : _status == 'busy'
                          ? 'Shown as Busy: users can see you but cannot call'
                          : 'Go online to start receiving calls'),
                  style: const TextStyle(color: _pGray, fontSize: 12, fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 12),
                _trioRow(),
              ]),
            ),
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
            _circleRow(kyc),
          ],
        ),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.value, this.color);
  final double value;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 5.0;
    final rect = (Offset.zero & size).deflate(stroke / 2);
    canvas.drawArc(rect, 0, 6.283185307179586, false, Paint()..style = PaintingStyle.stroke..strokeWidth = stroke..color = _pTrack);
    canvas.drawArc(rect, -1.5707963267948966, 6.283185307179586 * value, false,
        Paint()..style = PaintingStyle.stroke..strokeWidth = stroke..strokeCap = StrokeCap.round..color = color);
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) => old.value != value || old.color != color;
}
