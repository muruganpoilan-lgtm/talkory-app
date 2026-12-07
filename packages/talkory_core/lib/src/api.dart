import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

/// Override at build time: flutter run --dart-define=API_URL=https://api.example.com
/// 10.0.2.2 is the host machine as seen from the Android emulator.
const kBaseUrl = String.fromEnvironment('API_URL', defaultValue: 'http://10.0.2.2:3000');

/// Keep in sync with LANGUAGES in backend/src/partners.js
const kLanguages = ['Hindi', 'English', 'Tamil', 'Telugu', 'Bengali', 'Marathi', 'Odia', 'Bhojpuri', 'Malayalam', 'Kannada', 'Gujarati', 'Punjabi', 'Urdu', 'Assamese'];

/// How many coins users get for ₹1. Keep in sync with COINS_PER_RUPEE in backend/src/coins.js.
const kCoinsPerRupee = 3;

/// Coins shown to users: 3 coins = ₹1. Money stays in paise on the server, so this only changes how it is shown.
/// 3000 paise (₹30) -> "90", 5 -> "0.15", 30 -> "0.9", 1850 -> "55.5". Exact: paise x 3 is a whole number of hundredths.
String formatCoins(int paise) {
  final h = paise * kCoinsPerRupee; // hundredths of a coin
  if (h % 100 == 0) return '${h ~/ 100}';
  return (h / 100).toStringAsFixed(h % 10 == 0 ? 1 : 2);
}

/// What one chat message costs a user, in paise: ₹0.05 = 0.15 coins at 3 coins = ₹1. Keep in sync with MESSAGE_COST in backend/src/chat.js
const kMessageCostPaise = 5;

/// Free-call lengths read well either way: 30 -> "30 seconds", 180 -> "3 minutes".
String formatSeconds(dynamic seconds) {
  final s = (seconds as num?)?.round() ?? 0;
  if (s < 60) return '$s seconds';
  final m = s / 60;
  return '${m == m.roundToDouble() ? m.round() : m.toStringAsFixed(1)} minute${s == 60 ? '' : 's'}';
}

class ApiException implements Exception {
  ApiException(this.status, this.message);
  final int status;
  final String message;
  @override
  String toString() => message;
}

class CallSession {
  CallSession({required this.callId, required this.appId, required this.channel, required this.token, required this.uid});
  final String callId, appId, channel, token;
  final int uid;

  factory CallSession.fromJson(Map<String, dynamic> j) => CallSession(
        callId: j['callId'] as String,
        appId: j['appId'] as String,
        channel: j['channel'] as String,
        token: j['token'] as String,
        uid: j['uid'] as int,
      );
}

/// One host found by Random Call, with the call already ringing on their phone.
class RandomMatch {
  RandomMatch({required this.session, required this.partnerId, required this.partnerName, this.avatarUrl, this.tagline = '', this.ringSeconds = 15});
  final CallSession session;
  final String partnerId, partnerName;
  final String? avatarUrl;
  final String tagline;
  final int ringSeconds;

  factory RandomMatch.fromJson(Map<String, dynamic> j) => RandomMatch(
        session: CallSession.fromJson(j),
        partnerId: j['partnerId'] as String,
        partnerName: (j['partnerName'] ?? 'Someone') as String,
        avatarUrl: j['avatarUrl'] as String?,
        tagline: (j['tagline'] ?? '') as String,
        ringSeconds: (j['ringSeconds'] ?? 15) as int,
      );
}

class Partner {
  Partner.fromJson(Map<String, dynamic> j)
      : id = j['id'],
        name = j['display_name'],
        bio = j['bio'] ?? '',
        tagline = j['tagline'] ?? '',
        languages = List<String>.from(j['languages'] ?? []),
        ratePerMin = j['rate_per_min'],
        rating = double.tryParse('${j['rating_avg']}') ?? 0,
        ratingCount = j['rating_count'] ?? 0,
        busy = j['busy'] == true,
        status = (j['status'] as String?) ?? (j['busy'] == true ? 'busy' : 'online'),
        avatarUrl = j['avatar_url'],
        introUrl = j['intro_url'],
        verified = j['verified'] == true,
        favourite = j['favourite'] == true,
        booked = j['booked'] as int?;
  final String id, name, bio, tagline;
  bool favourite; // heart button: this user gets an alert when the host comes online
  int? booked; // place in this busy host's line (Book next), or null
  final String? introUrl; // approved voice intro, path like /intros/abc.m4a
  final String? avatarUrl; // path like /avatars/abc.jpg, prefix with Api.baseUrl
  final List<String> languages;
  final int ratePerMin, ratingCount;
  final double rating;
  final bool busy, verified;
  final String status; // 'online' | 'busy' | 'offline'
}

class Api {
  Api([this.baseUrl = kBaseUrl]);
  final String baseUrl;
  String? token;

  Future<void> load() async => token = (await SharedPreferences.getInstance()).getString('token');

  Future<void> logout() async {
    token = null;
    await (await SharedPreferences.getInstance()).remove('token');
  }

  Future<dynamic> _send(String method, String path, [Map<String, dynamic>? body]) async {
    final uri = Uri.parse('$baseUrl$path');
    final headers = {
      'Content-Type': 'application/json',
      if (token != null) 'Authorization': 'Bearer $token',
    };
    final payload = jsonEncode(body ?? {});
    final res = switch (method) {
      'GET' => await http.get(uri, headers: headers),
      'PUT' => await http.put(uri, headers: headers, body: payload),
      _ => await http.post(uri, headers: headers, body: payload),
    };
    final data = res.body.isEmpty ? null : jsonDecode(res.body);
    if (res.statusCode >= 400) {
      throw ApiException(res.statusCode, (data is Map ? data['error'] : null)?.toString() ?? 'Request failed');
    }
    return data;
  }

  // ---- auth
  /// Sends a login code, by SMS unless [channel] is 'whatsapp' or 'voice'.
  /// Returns the backup channels the server offers (empty when none are switched on).
  Future<List<String>> requestOtp(String phone, {String? channel}) async {
    final data = await _send('POST', '/auth/request-otp', {'phone': phone, if (channel != null) 'channel': channel});
    return data is Map ? List<String>.from(data['channels'] ?? const []) : <String>[];
  }

  Future<void> verifyOtp({
    required String phone,
    required String code,
    required String role,
    String? displayName,
    bool isAdult = false,
    bool acceptedTerms = false,
  }) async {
    final data = await _send('POST', '/auth/verify-otp', {
      'phone': phone,
      'code': code,
      'role': role,
      'displayName': displayName,
      'isAdult': isAdult,
      'acceptedTerms': acceptedTerms,
    });
    token = data['token'];
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('token', token!);
    // Remember this phone: next time this number logs in here without an OTP
    if (data['deviceToken'] is String) await prefs.setString('device:$role:$phone', data['deviceToken'] as String);
  }

  /// Log in without an OTP on a phone that passed the OTP before. Returns false when an OTP is needed instead.
  Future<bool> deviceLogin({required String phone, required String role}) async {
    final prefs = await SharedPreferences.getInstance();
    final dev = prefs.getString('device:$role:$phone');
    if (dev == null) return false;
    try {
      final data = await _send('POST', '/auth/device-login', {'phone': phone, 'role': role, 'deviceToken': dev});
      token = data['token'];
      await prefs.setString('token', token!);
      return true;
    } on ApiException catch (e) {
      if (e.status == 401) {
        await prefs.remove('device:$role:$phone'); // no longer valid: use the OTP
        return false;
      }
      rethrow;
    }
  }

  // ---- user app
  Future<List<Partner>> listPartners({String? language, String? query}) async {
    final params = <String, String>{'all': '1', if (language != null) 'language': language, if (query != null && query.isNotEmpty) 'q': query};
    final q = params.isEmpty ? '' : '?${Uri(queryParameters: params).query}';
    final data = await _send('GET', '/partners$q') as List;
    return data.map((e) => Partner.fromJson(e)).toList();
  }

  /// Hosts this user has called before (answered or missed) who are online right now, most recent first.
  Future<List<Partner>> bestFriendsOnline() async {
    final data = await _send('GET', '/partners/best-friends') as List;
    return data.map((e) => Partner.fromJson(e)).toList();
  }

  /// Book next slot with a busy host (on: true joins the line, false leaves it). Returns the place in line.
  Future<int?> bookSlot(String partnerId, bool on) async =>
      (await _send('POST', '/partners/$partnerId/book', {'on': on}) as Map)['position'] as int?;

  /// App health: 'call' or 'crash' report (see AppReports)
  Future<void> sendReport(String kind, Map<String, dynamic> body) => _send('POST', '/reports/$kind', body);

  /// Daily check-in: { claimedToday, streak, day (1-7), coins, rewards }
  Future<Map<String, dynamic>> dailyReward() async => Map<String, dynamic>.from(await _send('GET', '/checkin') as Map);
  Future<Map<String, dynamic>> collectDailyReward() async => Map<String, dynamic>.from(await _send('POST', '/checkin') as Map);

  /// Heart button on a host card.
  Future<void> setFavourite(String partnerId, bool on) => _send('POST', '/partners/$partnerId/favourite', {'on': on});

  Future<CallSession> startCall(String partnerId) async =>
      CallSession.fromJson(await _send('POST', '/calls', {'partnerId': partnerId}));

  /// Random Call: ring whichever host is free. Pass the hosts already tried in this search so
  /// a no-answer moves on instead of ringing the same person again. Null = nobody is free.
  Future<RandomMatch?> startRandomCall({List<String> exclude = const []}) async {
    final j = Map<String, dynamic>.from(await _send('POST', '/calls/random', {'exclude': exclude}) as Map);
    if (j['none'] == true) return null;
    return RandomMatch.fromJson(j);
  }

  /// {available: bool, seconds: 120, nextAt: ISO time or null}: the free 2-minute call (one every 3 hours)
  Future<Map<String, dynamic>> freeCallStatus() async => Map<String, dynamic>.from(await _send('GET', '/calls/free-status') as Map);

  // ---- host-started calls
  /// Host: ring a user who has messaged them.
  Future<CallSession> hostCall(String userId) async =>
      CallSession.fromJson(await _send('POST', '/host-calls', {'userId': userId}));

  /// User: returns {id, partner_name} while a host is ringing, else null.
  Future<Map<String, dynamic>?> hostCallIncoming() async =>
      (await _send('GET', '/host-calls/incoming')) as Map<String, dynamic>?;

  Future<CallSession> acceptHostCall(String id) async =>
      CallSession.fromJson(await _send('POST', '/host-calls/$id/accept'));

  Future<void> rejectHostCall(String id) => _send('POST', '/host-calls/$id/reject');

  /// Host side: {available, seconds, nextAt} for the user's own free 2 minutes, plus
  /// gift: {available, seconds, nextAt, used} for the host's own 3-minute giveaway.
  Future<Map<String, dynamic>> hostFreeStatus(String userId) async =>
      Map<String, dynamic>.from(await _send('GET', '/host-calls/free-status?userId=$userId'));

  // ---- partner app
  Future<void> setOnline(bool online) => _send('POST', '/partners/online', {'online': online});

  /// status: 'online' | 'busy' | 'offline'
  Future<void> setStatus(String status) => _send('POST', '/partners/online', {'status': status, 'online': status != 'offline'});

  /// Returns {id, user_name} or null.
  Future<Map<String, dynamic>?> incomingCall() async =>
      (await _send('GET', '/calls/incoming')) as Map<String, dynamic>?;

  // ---- admin app: generic calls to the admin endpoints, and starting video calls
  Future<dynamic> adminGet(String path) => _send('GET', path);
  Future<dynamic> adminPost(String path, [Map<String, dynamic>? body]) => _send('POST', path, body);
  Future<List<int>> adminBytes(String path) async {
    final res = await http.get(Uri.parse('$baseUrl$path'), headers: {if (token != null) 'Authorization': 'Bearer $token'});
    if (res.statusCode >= 400) throw ApiException(res.statusCode, 'File not found');
    return res.bodyBytes;
  }
  Future<CallSession> adminStartVideo(String accountId) async =>
      CallSession.fromJson(await _send('POST', '/admin/video-calls', {'accountId': accountId}));
  Future<String> adminVideoStatus(String id) async => (await _send('GET', '/admin/video-calls/$id') as Map)['status'] as String;
  Future<void> adminEndVideo(String id) => _send('POST', '/admin/video-calls/$id/end');

  // ---- video calls started by the Talkory team from the admin panel (apps can only answer them)
  Future<Map<String, dynamic>?> adminCallIncoming() async => (await _send('GET', '/admin-calls/incoming')) as Map<String, dynamic>?;
  Future<CallSession> acceptAdminCall(String id) async => CallSession.fromJson(await _send('POST', '/admin-calls/$id/accept'));
  Future<void> rejectAdminCall(String id) => _send('POST', '/admin-calls/$id/reject');
  Future<void> endAdminCall(String id) => _send('POST', '/admin-calls/$id/end');
  Future<String> adminCallStatus(String id) async => (await _send('GET', '/admin-calls/$id/status') as Map)['status'] as String;

  // ---- group meetings (free; only admins create them)
  Future<List<dynamic>> liveMeetings() async => ((await _send('GET', '/meetings/live')) as List?) ?? [];
  Future<CallSession> joinMeeting(String id) async => CallSession.fromJson(await _send('POST', '/meetings/$id/join'));
  Future<String> meetingStatus(String id) async => (await _send('GET', '/meetings/$id/status') as Map)['status'] as String;
  Future<Map<String, dynamic>> adminCreateMeeting({required String title, required String audience, List<String> accountIds = const [], DateTime? scheduledAt}) async =>
      Map<String, dynamic>.from(await _send('POST', '/admin/meetings', {
        'title': title,
        'audience': audience,
        if (accountIds.isNotEmpty) 'accountIds': accountIds,
        if (scheduledAt != null) 'scheduledAt': scheduledAt.toUtc().toIso8601String(),
      }) as Map);
  Future<CallSession> adminJoinMeeting(String id) async => CallSession.fromJson(await _send('POST', '/admin/meetings/$id/join'));
  Future<String> adminMeetingStatus(String id) async => (await _send('GET', '/admin/meetings/$id') as Map)['status'] as String;
  Future<void> adminEndMeeting(String id) => _send('POST', '/admin/meetings/$id/end');

  Future<CallSession> acceptCall(String id) async =>
      CallSession.fromJson(await _send('POST', '/calls/$id/accept'));

  Future<void> rejectCall(String id) => _send('POST', '/calls/$id/reject');

  // ---- wallet (amounts in paise)
  /// Activity feed, 30 per page: [{kind: topup|call|refund|adjustment, id, amount (paise, negative = spent), at, counterpart, seconds}]
  Future<List<Map<String, dynamic>>> walletHistory(int page) async =>
      (await _send('GET', '/wallet/history?page=$page') as List).map((e) => Map<String, dynamic>.from(e)).toList();

  Future<int> walletBalance() async => (await _send('GET', '/wallet'))['balance'] as int;

  /// Returns {orderId, keyId, amount, currency} for Razorpay checkout.
  Future<Map<String, dynamic>> createTopup(int amountRupees) async =>
      Map<String, dynamic>.from(await _send('POST', '/wallet/topup', {'amountRupees': amountRupees}));

  /// Coin packs: [{id, pay (rupees), coins, tag}]
  Future<List<Map<String, dynamic>>> topupPacks() async =>
      (await _send('GET', '/wallet/packs') as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  Future<Map<String, dynamic>> createPackTopup(String packId) async =>
      Map<String, dynamic>.from(await _send('POST', '/wallet/topup', {'packId': packId}));

  /// Sends the checkout result for server-side signature verification. Returns the new balance.
  Future<int> verifyTopup({required String orderId, required String paymentId, required String signature}) async =>
      (await _send('POST', '/wallet/topup/verify', {'orderId': orderId, 'paymentId': paymentId, 'signature': signature}))['balance'] as int;

  // ---- partner earnings & payouts (amounts in paise)
  Future<Map<String, dynamic>> partnerEarnings() async =>
      Map<String, dynamic>.from(await _send('GET', '/partner/earnings'));

  Future<void> setPayoutMethod(String upiId, {String? upiApp}) => _send('PUT', '/partner/payout-method', {'upiId': upiId, if (upiApp != null) 'upiApp': upiApp});

  Future<void> requestPayout(int amountRupees) => _send('POST', '/partner/payouts', {'amountRupees': amountRupees});

  // ---- push token registration (platform: 'android' | 'ios')
  Future<void> registerDevice({required String platform, required String pushToken, String? voipToken}) =>
      _send('POST', '/devices', {'platform': platform, 'pushToken': pushToken, 'voipToken': voipToken});

  Future<void> unregisterDevice(String pushToken) => _send('POST', '/devices/unregister', {'pushToken': pushToken});

  // ---- post-call (the server works out who the other party is from the call)
  Future<void> rateCall(String callId, int stars, String comment) =>
      _send('POST', '/calls/$callId/rate', {'stars': stars, 'comment': comment});
  Future<void> reportCall(String callId, String reason) => _send('POST', '/calls/$callId/report', {'reason': reason});
  Future<void> blockCall(String callId, {String? reason}) => _send('POST', '/calls/$callId/block', {'reason': reason});

  /// {status, secondsLeft}: secondsLeft is null for the partner side.
  Future<Map<String, dynamic>> callStatus(String callId) async =>
      Map<String, dynamic>.from(await _send('GET', '/calls/$callId/status'));

  // ---- partner profile
  Future<void> uploadAvatar(String imageBase64) => _send('POST', '/partner/avatar', {'imageBase64': imageBase64});
  Future<void> removeAvatar() => _send('POST', '/partner/avatar/remove');

  /// Hosts: this week's call hours and Paradise level {seconds, tier{key,name}, next{name,secondsToGo}, lastWeek{seconds,tier}}.
  /// Host app: weekly leaderboard { top: [...], me: {...}, bonuses: [rupees] }
  Future<Map<String, dynamic>> leaderboard() async => Map<String, dynamic>.from(await _send('GET', '/partners/leaderboard') as Map);
  Future<Map<String, dynamic>> weeklyTier() async => Map<String, dynamic>.from(await _send('GET', '/partners/weekly-tier'));
  /// Hosts: today's online time against the daily minimum {enabled, seconds, requiredSeconds, penaltyPaise, blockMinutes}.
  /// Host app: "my screen is on" signal, sent every 20 s while the app is in front. Online time only counts while it arrives.
  Future<void> heartbeat() async { await _send('POST', '/partners/heartbeat'); }
  /// User app: "my screen is on" signal, every 20 s while open. This is what makes a user show as online to hosts.
  Future<void> userHeartbeat() async { await _send('POST', '/account/heartbeat'); }
  Future<List<String>> nicknameSuggestions() async => (((await _send('GET', '/partners/nickname-suggestions')) as List?) ?? []).map((e) => '$e').toList();
  /// The gift shop: [{key, emoji, name, coins, hostCoins}]
  Future<List<Map<String, dynamic>>> gifts() async => ((await _send('GET', '/gifts')) as List).map((e) => Map<String, dynamic>.from(e)).toList();
  /// Sends a gift from a chat ([hostId]) or during a call ([callId]). Throws ApiException(402) when out of coins.
  Future<Map<String, dynamic>> sendGift(String giftKey, {String? hostId, String? callId}) async =>
      Map<String, dynamic>.from(await _send('POST', '/gifts/send', {'giftKey': giftKey, if (hostId != null) 'hostId': hostId, if (callId != null) 'callId': callId}));
  Future<void> setShowOnline(bool on) async { await _send('PUT', '/account/show-online', {'showOnline': on}); }
  /// Host app: users who have the app open now. Each: {id, name, busy}.
  Future<List<Map<String, dynamic>>> onlineUsers() async => ((await _send('GET', '/partners/online-users')) as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  /// New-user offer: {enabled, rupees, coins, minSeconds, newUserDays}
  Future<Map<String, dynamic>> firstCallOffer() async => Map<String, dynamic>.from(await _send('GET', '/partners/first-call-offer') as Map);
  Future<Map<String, dynamic>> onlineToday() async => Map<String, dynamic>.from(await _send('GET', '/partners/online-today'));
  Future<Map<String, dynamic>> myProfile() async => Map<String, dynamic>.from(await _send('GET', '/partners/me'));

  Future<void> saveProfile({required String displayName, String tagline = '', required String bio, required List<String> languages, required int rateRupees}) =>
      _send('PUT', '/partners/me', {'displayName': displayName, 'tagline': tagline, 'bio': bio, 'languages': languages, 'rateRupees': rateRupees});

  // ---- partner KYC
  /// {status: pending|approved|rejected, submitted, note, docs: [id_front, selfie]}
  Future<Map<String, dynamic>> userAgreement() async => Map<String, dynamic>.from(await _send('GET', '/account/agreement'));
  Future<void> signUserAgreement({required String fullName, required String signaturePng}) =>
      _send('POST', '/account/agreement', {'fullName': fullName, 'signaturePng': signaturePng, 'agree': true});
  Future<Map<String, dynamic>> partnerContract() async => Map<String, dynamic>.from(await _send('GET', '/partner/contract'));
  Future<void> signContract(String fullName, String signaturePng) => _send('POST', '/partner/contract/sign', {'fullName': fullName, 'signaturePng': signaturePng, 'agree': true});
  Future<Map<String, dynamic>> kycStatus() async => Map<String, dynamic>.from(await _send('GET', '/partner/kyc/status'));

  Future<void> uploadKycDocument(String kind, String imageBase64) =>
      _send('POST', '/partner/kyc/documents', {'kind': kind, 'imageBase64': imageBase64});

  Future<void> submitKyc() => _send('POST', '/partner/kyc/submit');

  /// {role, displayName, phone, avatarUrl, supportEmail}
  Future<Map<String, dynamic>> accountMe() async => Map<String, dynamic>.from(await _send('GET', '/account/me'));

  /// Approximate position, shared only after the person allowed location in the phone's permission box.
  Future<void> saveLocation(double lat, double lng) => _send('PUT', '/account/location', {'lat': lat, 'lng': lng});

  Future<void> setGst(String gstin) => _send('PUT', '/account/gst', {'gstNumber': gstin});

  // ---- user's own photo (only they see it)
  Future<void> uploadUserAvatar(String imageBase64) => _send('POST', '/account/avatar', {'imageBase64': imageBase64});
  Future<void> removeUserAvatar() => _send('POST', '/account/avatar/remove');

  // ---- partner voice intro (reviewed by admin before users can hear it)
  Future<void> uploadIntro(String audioBase64) => _send('POST', '/partner/intro', {'audioBase64': audioBase64});
  Future<void> removeIntro() => _send('POST', '/partner/intro/remove');

  // ---- chat. Users pay ₹0.05 (0.15 coins) per message they send; host replies are free.
  /// [{id (other person), name, avatar_url, last_body, last_at, unread}]
  Future<List<Map<String, dynamic>>> chatThreads() async =>
      (await _send('GET', '/chat/threads') as List).map((e) => Map<String, dynamic>.from(e)).toList();

  Future<int> chatUnread() async => (await _send('GET', '/chat/unread'))['unread'] as int;

  /// [{id, body, created_at, mine}] oldest first. Pass [after] to get only newer messages.
  Future<List<Map<String, dynamic>>> chatMessages(String otherId, {int after = 0}) async =>
      (await _send('GET', '/chat/$otherId/messages?after=$after') as List).map((e) => Map<String, dynamic>.from(e)).toList();

  /// True once this user and host have had more than 5 answered calls together.
  Future<bool> isBestFriend(String otherId) async => (await chatInfo(otherId))['bestFriend'] == true;
  /// Chat screen header: {bestFriend, calls, minutes, bestFriendMinutes, status ('online'|'busy'|'offline', user app only)}
  Future<Map<String, dynamic>> chatInfo(String otherId) async => Map<String, dynamic>.from(await _send('GET', '/chat/$otherId/info') as Map);

  /// Returns the stored message (plus `balance` in paise for users). Throws ApiException(402) when out of coins.
  Future<Map<String, dynamic>> sendMessage(String otherId, String body) async =>
      Map<String, dynamic>.from(await _send('POST', '/chat/$otherId', {'body': body}));

  /// Hosts only: "<name> is online. Call now!" in the chat and on the user's phone. Free; limited per user and per day.
  Future<Map<String, dynamic>> pingUser(String otherId) async => Map<String, dynamic>.from(await _send('POST', '/chat/$otherId/ping', {}));

  // Voice message: M4A (AAC) recording as base64, up to 30 seconds. Same price as a text message.
  Future<Map<String, dynamic>> sendVoice(String otherId, String audioBase64, int seconds) async =>
      Map<String, dynamic>.from(await _send('POST', '/chat/$otherId/voice', {'audioBase64': audioBase64, 'seconds': seconds}));
  Future<List<int>> voiceBytes(String otherId, int messageId) async {
    final res = await http.get(Uri.parse('$baseUrl/chat/$otherId/voice/$messageId'), headers: {if (token != null) 'Authorization': 'Bearer $token'});
    if (res.statusCode >= 400) throw ApiException(res.statusCode, 'Voice message not found');
    return res.bodyBytes;
  }
  // Ticks on my messages: ids up to deliveredUpTo have reached them, up to readUpTo they have read.
  Future<Map<String, dynamic>> chatTicks(String otherId) async =>
      Map<String, dynamic>.from(await _send('GET', '/chat/$otherId/ticks') as Map);
  Future<void> reportChat(String otherId, String reason) => _send('POST', '/chat/$otherId/report', {'reason': reason});
  Future<void> blockChat(String otherId, {String? reason}) => _send('POST', '/chat/$otherId/block', {'reason': reason});

  // ---- refer and earn
  Future<Map<String, dynamic>> referral() async =>
      Map<String, dynamic>.from(await _send('GET', '/referrals/me'));
  Future<Map<String, dynamic>> useReferralCode(String code) async =>
      Map<String, dynamic>.from(await _send('POST', '/referrals/claim', {'code': code}));

  // ---- customer support tickets (both apps)
  /// [{id, subject, status, customer_unread, updated_at, last_body}]
  Future<List<Map<String, dynamic>>> supportTickets() async =>
      (await _send('GET', '/support-tickets') as List).map((e) => Map<String, dynamic>.from(e)).toList();

  Future<void> createSupportTicket(String subject, String body) => _send('POST', '/support-tickets', {'subject': subject, 'body': body});

  /// {ticket: {id, subject, status}, messages: [{id, from_admin, body, created_at}]}
  Future<Map<String, dynamic>> supportTicket(String id) async => Map<String, dynamic>.from(await _send('GET', '/support-tickets/$id'));

  Future<void> replySupportTicket(String id, String body) => _send('POST', '/support-tickets/$id/reply', {'body': body});

  Future<void> deleteAccount() => _send('POST', '/account/delete', {'confirm': 'DELETE'});

  // ---- both
  Future<void> endCall(String id) => _send('POST', '/calls/$id/end');
}
