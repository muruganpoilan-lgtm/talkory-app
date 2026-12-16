// Talkory Partner - Host home screen (pink theme, white background).
// Self-contained: copy this file into lib/screens/ and open HostHomeScreen().
// Needs only the Flutter SDK (no extra packages). Sample values are placeholders:
// replace them with your real data (name, level, hours, coins, calls, users).

import 'dart:math' as math;
import 'package:flutter/material.dart';

class TK {
  static const pink = Color(0xFFC81D64);
  static const pinkSoft = Color(0xFFFDEEF5);
  static const pinkCard = Color(0xFFFDF2F7);
  static const pinkTrack = Color(0xFFFCE4EF);
  static const pinkBorder = Color(0xFFF6CFE0);
  static const ink = Color(0xFF4A1030);
  static const gray = Color(0xFF5B5670);
  static const gold = Color(0xFFD4A537);
  static const goldDark = Color(0xFF8A6414);
  static const blue = Color(0xFF2563EB);
  static const green = Color(0xFF16A34A);
  static const amber = Color(0xFFD97706);
  static const offline = Color(0xFF6B6785);
}

enum HostStatus { online, busy, offline }

class HostHomeScreen extends StatefulWidget {
  const HostHomeScreen({super.key});

  @override
  State<HostHomeScreen> createState() => _HostHomeScreenState();
}

class _HostHomeScreenState extends State<HostHomeScreen> {
  HostStatus status = HostStatus.online;
  int tab = 0;

  // Placeholder data
  final String name = 'Priya Kumari';
  final String level = 'Blue Paradise';
  final double weekHours = 6.2, weekGoal = 7;
  final double onlineHours = 2.58, onlineGoal = 4; // 2h 35m
  final int earningsCoins = 540;
  final int callsToday = 9;
  final List<String> users = ['Arun K', 'Vignesh R'];

  static const notes = {
    HostStatus.online: 'Users can see you and call you. Online time is counting.',
    HostStatus.busy: 'Users see you as busy and cannot call you.',
    HostStatus.offline: 'You are hidden from users. Online time is paused.',
  };

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
                children: [
                  _header(),
                  const SizedBox(height: 12),
                  _statusSwitch(),
                  const SizedBox(height: 8),
                  Text(notes[status]!,
                      style: const TextStyle(fontSize: 12, color: TK.gray, fontWeight: FontWeight.w500)),
                  const SizedBox(height: 12),
                  _trioRow(),
                  const SizedBox(height: 12),
                  _search(),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text('Users online',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: TK.ink)),
                      TextButton(
                        onPressed: () {},
                        child: const Text('See all',
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: TK.pink)),
                      ),
                    ],
                  ),
                  for (final u in users) _userRow(u),
                ],
              ),
            ),
            _bottomNav(),
          ],
        ),
      ),
    );
  }

  Widget _header() {
    return Row(
      children: [
        Container(
          width: 46,
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: const LinearGradient(colors: [Color(0xFFE8508F), TK.ink]),
            border: Border.all(color: TK.gold, width: 2),
          ),
          child: const Text('PK',
              style: TextStyle(color: Color(0xFFF3D27A), fontWeight: FontWeight.w800, fontSize: 16)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: TK.ink)),
              const SizedBox(height: 4),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                decoration: BoxDecoration(
                    color: const Color(0xFFE6EEFF), borderRadius: BorderRadius.circular(999)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Container(width: 7, height: 7, decoration: const BoxDecoration(color: TK.blue, shape: BoxShape.circle)),
                  const SizedBox(width: 6),
                  Text(level,
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF1D4ED8))),
                ]),
              ),
            ],
          ),
        ),
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: TK.pinkBorder)),
          child: IconButton(
            tooltip: 'Notifications',
            onPressed: () {},
            icon: const Icon(Icons.notifications_none_rounded, color: TK.ink),
          ),
        ),
      ],
    );
  }

  Widget _statusSwitch() {
    Widget seg(HostStatus s, String label, Color dot) {
      final on = s == status;
      return Expanded(
        child: GestureDetector(
          onTap: () => setState(() => status = s),
          child: Container(
            height: 44,
            decoration: BoxDecoration(
              color: on ? Colors.white : Colors.transparent,
              borderRadius: BorderRadius.circular(12),
              boxShadow: on ? const [BoxShadow(color: Color(0x2E4A1030), blurRadius: 4, offset: Offset(0, 1))] : null,
            ),
            alignment: Alignment.center,
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Container(width: 9, height: 9, decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
              const SizedBox(width: 8),
              Text(label,
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: on ? TK.ink : TK.gray)),
            ]),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: TK.pinkSoft, borderRadius: BorderRadius.circular(16)),
      child: Row(children: [
        seg(HostStatus.online, 'Online', TK.green),
        const SizedBox(width: 4),
        seg(HostStatus.busy, 'Busy', TK.amber),
        const SizedBox(width: 4),
        seg(HostStatus.offline, 'Offline', TK.offline),
      ]),
    );
  }

  Widget _trioRow() {
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            flex: 10,
            child: _ringCard(
              value: weekHours / weekGoal,
              color: TK.blue,
              center: '${weekHours}h',
              title: 'This week',
              sub: 'of ${weekGoal.toInt()}h',
              subColor: TK.gray,
              centerSize: 12,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(flex: 13, child: _middleCard()),
          const SizedBox(width: 8),
          Expanded(
            flex: 10,
            child: _ringCard(
              value: onlineHours / onlineGoal,
              color: TK.gold,
              center: '2h35m',
              title: 'Online today',
              sub: 'goal ${onlineGoal.toInt()}h',
              subColor: TK.goldDark,
              centerSize: 10,
            ),
          ),
        ],
      ),
    );
  }

  Widget _ringCard({
    required double value,
    required Color color,
    required String center,
    required String title,
    required String sub,
    required Color subColor,
    required double centerSize,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
      decoration: BoxDecoration(color: TK.pinkCard, borderRadius: BorderRadius.circular(16)),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          SizedBox(
            width: 52,
            height: 52,
            child: CustomPaint(
              painter: _RingPainter(value.clamp(0, 1).toDouble(), color),
              child: Center(
                child: Text(center,
                    style: TextStyle(fontSize: centerSize, fontWeight: FontWeight.w800, color: TK.ink)),
              ),
            ),
          ),
          const SizedBox(height: 4),
          Text(title,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: TK.ink)),
          Text(sub, style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: subColor)),
        ],
      ),
    );
  }

  Widget _middleCard() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: TK.pinkBorder),
      ),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text("Today's earnings",
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: TK.gray)),
          const SizedBox(height: 2),
          Row(children: [
            const _Coin(size: 18),
            const SizedBox(width: 6),
            Text('$earningsCoins',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: TK.ink)),
          ]),
          const SizedBox(height: 10),
          const Text('Calls today',
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: TK.gray)),
          const SizedBox(height: 2),
          Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
            Text('$callsToday',
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: TK.ink)),
            const SizedBox(width: 4),
            const Text('answered',
                style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: TK.gray)),
          ]),
        ],
      ),
    );
  }

  Widget _search() {
    return TextField(
      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: TK.ink),
      decoration: InputDecoration(
        hintText: 'Search by user name',
        hintStyle: const TextStyle(color: TK.gray),
        prefixIcon: const Icon(Icons.search_rounded, color: TK.gray),
        contentPadding: const EdgeInsets.symmetric(vertical: 12),
        enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(22), borderSide: const BorderSide(color: TK.pinkBorder)),
        focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(22), borderSide: const BorderSide(color: TK.pink, width: 1.5)),
      ),
    );
  }

  Widget _userRow(String u) {
    final initials = u.split(' ').map((p) => p[0]).take(2).join();
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: TK.pinkBorder),
      ),
      child: Row(children: [
        Stack(clipBehavior: Clip.none, children: [
          CircleAvatar(
            radius: 20,
            backgroundColor: TK.pinkTrack,
            child: Text(initials, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: TK.pink)),
          ),
          Positioned(
            right: -1,
            bottom: -1,
            child: Container(
              width: 12,
              height: 12,
              decoration: BoxDecoration(
                  color: TK.green, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 2)),
            ),
          ),
        ]),
        const SizedBox(width: 12),
        Expanded(
          child: Text(u, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: TK.ink)),
        ),
        SizedBox(
          height: 44,
          child: FilledButton(
            onPressed: () {},
            style: FilledButton.styleFrom(
              backgroundColor: TK.pink,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              padding: const EdgeInsets.symmetric(horizontal: 14),
            ),
            child: const Text('Call', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
          ),
        ),
      ]),
    );
  }

  Widget _bottomNav() {
    const items = [
      (Icons.home_outlined, Icons.home_rounded, 'Home'),
      (Icons.people_outline_rounded, Icons.people_rounded, 'Users'),
      (Icons.chat_bubble_outline_rounded, Icons.chat_bubble_rounded, 'Chats'),
      (Icons.person_outline_rounded, Icons.person_rounded, 'Profile'),
    ];
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: TK.pinkBorder)),
      ),
      padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++)
            Expanded(
              child: InkWell(
                onTap: () => setState(() => tab = i),
                child: SizedBox(
                  height: 48,
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(tab == i ? items[i].$2 : items[i].$1, color: tab == i ? TK.pink : TK.gray, size: 22),
                    const SizedBox(height: 2),
                    Text(items[i].$3,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: tab == i ? FontWeight.w800 : FontWeight.w600,
                            color: tab == i ? TK.pink : TK.gray)),
                  ]),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Coin extends StatelessWidget {
  final double size;
  const _Coin({required this.size});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: TK.gold,
        shape: BoxShape.circle,
        border: Border.all(color: TK.goldDark, width: 1.5),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  final double value;
  final Color color;
  _RingPainter(this.value, this.color);

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 5.0;
    final rect = Offset.zero & size;
    final arcRect = rect.deflate(stroke / 2);
    final track = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..color = TK.pinkTrack;
    final bar = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = stroke
      ..strokeCap = StrokeCap.round
      ..color = color;
    canvas.drawArc(arcRect, 0, math.pi * 2, false, track);
    canvas.drawArc(arcRect, -math.pi / 2, math.pi * 2 * value, false, bar);
  }

  @override
  bool shouldRepaint(covariant _RingPainter old) => old.value != value || old.color != color;
}
