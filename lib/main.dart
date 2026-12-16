import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const TapInApp());

const navy = Color(0xFF0B1A33);
const navy2 = Color(0xFF0E4256);
const teal = Color(0xFF0D7A7F);
const tealLight = Color(0xFF5EEAD4);
const bg = Color(0xFFF2F6F9);
const muted = Color(0xFF7D93A8);

String pad(int n) => n.toString().padLeft(2, '0');
String dateStrOf(DateTime d) => '${d.year}-${pad(d.month)}-${pad(d.day)}';
String todayStr() => dateStrOf(DateTime.now());
DateTime parseDate(String s) {
  final p = s.split('-').map(int.parse).toList();
  return DateTime(p[0], p[1] - 1, p[2]);
}

String fmtTime(int? ts) {
  if (ts == null) return '-';
  final d = DateTime.fromMillisecondsSinceEpoch(ts);
  var h = d.hour;
  final ap = h >= 12 ? 'PM' : 'AM';
  h = h % 12 == 0 ? 12 : h % 12;
  return '$h:${pad(d.minute)} $ap';
}

String fmtDur(num mins) {
  final m = mins.round().abs();
  final h = m ~/ 60, r = m % 60;
  if (h == 0) return '${r}m';
  return r == 0 ? '${h}h' : '${h}h ${r}m';
}

String fmtMoney(num v, String cur) =>
    '$cur ${v.round().toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (m) => ',')}';

String monthLabel(String ym) {
  final p = ym.split('-').map(int.parse).toList();
  const names = [
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December',
  ];
  return '${names[p[1] - 1]} ${p[0]}';
}

String hashPin(String pin) {
  var h = 5381;
  for (final c in 'tapin:$pin'.codeUnits) {
    h = ((h << 5) + h + c) & 0x7fffffff;
  }
  return h.toString();
}

bool gateOpenNow() {
  final n = DateTime.now();
  final mins = n.hour * 60 + n.minute;
  return mins >= 540 && mins < 1260;
}

class Store extends ChangeNotifier {
  Map<String, dynamic> db = defaultDb();
  Map<String, dynamic>? session;
  Map<String, dynamic>? auth;
  String? lastError;
  Timer? _syncTimer;
  Timer? _pushTimer;
  bool _applyingRemote = false;

  static Map<String, dynamic> defaultDb() => {
        'settings': {
          'company': 'My Company',
          'shiftHours': 8,
          'breakMins': 60,
          'breakInside': true,
          'fixedStart': true,
          'startTime': '10:00',
          'graceMins': 10,
          'weeklyOff': 0,
          'currency': 'Rs',
          'absencePenalty': 1000,
          'latePenaltyPerMin': 0,
          'officeLat': null,
          'officeLng': null,
          'officeRadius': 200,
        },
        'cloud': {
          'enabled': false,
          'projectId': '',
          'apiKey': '',
          'companyCode': '',
        },
        'owner': null,
        'employees': [],
        'attendance': {},
        'nextEmp': 1,
        'meta': {'updatedAt': 0, 'suspended': false, 'suspendedAt': 0},
        'deletedIds': {},
        'deletedDays': {},
      };

  Map<String, dynamic> get settings =>
      Map<String, dynamic>.from(db['settings'] as Map);
  List<dynamic> get employees => db['employees'] as List;
  Map<String, dynamic> get attendance =>
      Map<String, dynamic>.from(db['attendance'] as Map);
  bool get isOwner => session?['owner'] == true;
  bool get isAdmin => session?['role'] == 'admin';

  List<dynamic> visibleEmployees() =>
      employees.where((e) => isOwner || e['role'] != 'admin').toList();

  Map<String, dynamic>? empById(String id) {
    for (final e in employees) {
      if (e['id'] == id) return Map<String, dynamic>.from(e as Map);
    }
    return null;
  }

  Map<String, dynamic>? attOf(String empId, String ds) {
    final days = (db['attendance'] as Map)[empId];
    if (days == null || days[ds] == null) return null;
    return Map<String, dynamic>.from(days[ds] as Map);
  }

  void setAtt(String empId, String ds, Map<String, dynamic>? rec) {
    final att = db['attendance'] as Map;
    att[empId] ??= {};
    if (rec != null) {
      rec['mtime'] = DateTime.now().millisecondsSinceEpoch;
      att[empId][ds] = rec;
    } else {
      (att[empId] as Map).remove(ds);
    }
    save();
  }

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('tapinDbV1');
    if (raw != null) {
      db = {...defaultDb(), ...jsonDecode(raw) as Map<String, dynamic>};
      db['settings'] = {
        ...defaultDb()['settings'] as Map,
        ...Map<String, dynamic>.from(db['settings'] as Map),
      };
    }
    final s = prefs.getString('tapinSessionV1');
    if (s != null) {
      final parsed = jsonDecode(s) as Map<String, dynamic>;
      if (parsed['owner'] == true && db['owner'] != null) session = parsed;
      if (parsed['empId'] != null &&
          employees.any(
            (e) => e['id'] == parsed['empId'] && e['active'] == true,
          )) {
        session = parsed;
      }
    }
    final a = prefs.getString('tapinAuthV1');
    if (a != null) auth = jsonDecode(a) as Map<String, dynamic>;
    pruneDeleted();
    notifyListeners();
    if (cloudReady) {
      await cloudPull();
      startAutoSync();
    }
  }

  void save({bool skipSync = false}) {
    pruneDeleted();
    if (!_applyingRemote) {
      (db['meta'] as Map)['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    }
    SharedPreferences.getInstance().then((p) {
      p.setString('tapinDbV1', jsonEncode(db));
      if (session != null) {
        p.setString('tapinSessionV1', jsonEncode(session));
      } else {
        p.remove('tapinSessionV1');
      }
      if (auth != null) {
        p.setString('tapinAuthV1', jsonEncode(auth));
      } else {
        p.remove('tapinAuthV1');
      }
    });
    if (!skipSync && !_applyingRemote && cloudReady) {
      _pushTimer?.cancel();
      _pushTimer = Timer(const Duration(milliseconds: 900), cloudPush);
    }
    notifyListeners();
  }

  void pruneDeleted() {
    final deletedIds = db['deletedIds'] as Map? ?? {};
    (db['employees'] as List).removeWhere((e) =>
        deletedIds[e['id']] != null &&
        (deletedIds[e['id']] as num) >= ((e['updatedAt'] ?? 0) as num));
    final dd = db['deletedDays'] as Map? ?? {};
    dd.forEach((k, v) {
      final parts = k.toString().split('|');
      final days = (db['attendance'] as Map)[parts[0]];
      final rec = days?[parts[1]];
      if (rec != null &&
          !(rec['in'] != null && (rec['in'] as num) > (v as num))) {
        (days as Map).remove(parts[1]);
      }
    });
  }

  void autoGateOutCheck() {
    final now = DateTime.now();
    var changed = false;
    for (var back = 0; back < 7; back++) {
      final d = DateTime(now.year, now.month, now.day - back);
      final close = DateTime(d.year, d.month, d.day, 21);
      if (now.isBefore(close)) continue;
      final ds = dateStrOf(d);
      for (final e in employees) {
        final rec = attOf(e['id'], ds);
        if (rec != null && rec['in'] != null && rec['out'] == null) {
          for (final b in (rec['breaks'] as List? ?? [])) {
            b['e'] ??= close.millisecondsSinceEpoch;
          }
          rec['out'] = close.millisecondsSinceEpoch;
          rec['autoOut'] = true;
          (db['attendance'] as Map)[e['id']][ds] = rec;
          changed = true;
        }
      }
    }
    if (changed) {
      save();
      pushNow();
    }
  }

  bool get cloudReady {
    final c = db['cloud'] as Map;
    return c['enabled'] == true &&
        (c['projectId'] as String).isNotEmpty &&
        (c['apiKey'] as String).isNotEmpty &&
        (c['companyCode'] as String).isNotEmpty;
  }

  String get cloudUrl {
    final c = db['cloud'] as Map;
    return 'https://firestore.googleapis.com/v1/projects/${Uri.encodeComponent(c['projectId'])}/databases/(default)/documents/companies/${Uri.encodeComponent(c['companyCode'])}?key=${Uri.encodeComponent(c['apiKey'])}';
  }

  Future<dynamic> httpJson(String method, String url, [Object? body]) async {
    final client = HttpClient();
    try {
      final req = await client.openUrl(method, Uri.parse(url));
      req.headers.contentType = ContentType.json;
      final token = await ensureToken();
      if (token != null) req.headers.set('Authorization', 'Bearer $token');
      if (body != null) req.write(jsonEncode(body));
      final res = await req.close();
      final text = await res.transform(utf8.decoder).join();
      return {
        'status': res.statusCode,
        'json': text.isEmpty ? {} : jsonDecode(text),
      };
    } finally {
      client.close();
    }
  }

  Future<String?> ensureToken() async {
    if (auth == null) return null;
    final exp = (auth!['expiry'] as num?)?.toInt() ?? 0;
    if (DateTime.now().millisecondsSinceEpoch < exp - 60000) {
      return auth!['idToken'] as String?;
    }
    final apiKey = (db['cloud'] as Map)['apiKey'];
    final client = HttpClient();
    try {
      final req = await client.postUrl(
        Uri.parse('https://securetoken.googleapis.com/v1/token?key=$apiKey'),
      );
      req.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      req.write(
        'grant_type=refresh_token&refresh_token=${Uri.encodeComponent(auth!['refreshToken'] ?? '')}',
      );
      final res = await req.close();
      final j = jsonDecode(await res.transform(utf8.decoder).join());
      if (res.statusCode == 200) {
        auth!['idToken'] = j['id_token'];
        auth!['refreshToken'] = j['refresh_token'];
        auth!['expiry'] = DateTime.now().millisecondsSinceEpoch +
            int.parse(j['expires_in'].toString()) * 1000;
        save(skipSync: true);
        return auth!['idToken'] as String?;
      }
    } catch (_) {
    } finally {
      client.close();
    }
    return auth!['idToken'] as String?;
  }

  Future<Map<String, dynamic>> authCall(
    String action,
    Map<String, dynamic> body,
  ) async {
    final apiKey = (db['cloud'] as Map)['apiKey'];
    final client = HttpClient();
    try {
      final req = await client.postUrl(
        Uri.parse(
          'https://identitytoolkit.googleapis.com/v1/accounts:$action?key=$apiKey',
        ),
      );
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
      final res = await req.close();
      final j = jsonDecode(await res.transform(utf8.decoder).join())
          as Map<String, dynamic>;
      if (res.statusCode != 200) {
        throw Exception(j['error']?['message'] ?? 'AUTH_FAILED');
      }
      return j;
    } finally {
      client.close();
    }
  }

  void storeAuth(Map<String, dynamic> j, String email) {
    auth = {
      'uid': j['localId'],
      'email': email,
      'idToken': j['idToken'],
      'refreshToken': j['refreshToken'],
      'expiry': DateTime.now().millisecondsSinceEpoch +
          int.parse((j['expiresIn'] ?? '3600').toString()) * 1000,
    };
  }

  Future<void> authSignIn(String email, String password) async {
    final j = await authCall('signInWithPassword', {
      'email': email,
      'password': password,
      'returnSecureToken': true,
    });
    storeAuth(j, email);
  }

  Future<void> authSignUp(String email, String password) async {
    final j = await authCall('signUp', {
      'email': email,
      'password': password,
      'returnSecureToken': true,
    });
    storeAuth(j, email);
  }

  String authEmailFor(String username) =>
      '$username@${(db['cloud'] as Map)['companyCode']}.tapin.app';

  List<String> membersList() {
    final out = <String>{};
    final owner = db['owner'] as Map?;
    if (owner?['authUid'] != null) out.add(owner!['authUid']);
    for (final e in employees) {
      if (e['authUid'] != null) out.add(e['authUid']);
    }
    if (auth?['uid'] != null) out.add(auth!['uid']);
    return out.toList();
  }

  Map<String, dynamic> mergeDb(Map<String, dynamic> a, Map<String, dynamic> b) {
    final newer = ((a['meta']?['updatedAt'] ?? 0) as num) >=
            ((b['meta']?['updatedAt'] ?? 0) as num)
        ? a
        : b;
    final out = jsonDecode(jsonEncode(newer)) as Map<String, dynamic>;
    final empMap = <String, dynamic>{};
    for (final src in [a, b]) {
      for (final e in (src['employees'] as List? ?? [])) {
        final cur = empMap[e['id']];
        if (cur == null || (e['updatedAt'] ?? 0) >= (cur['updatedAt'] ?? 0)) {
          empMap[e['id']] = e;
        }
      }
    }
    final deleted = <String, dynamic>{};
    for (final src in [a, b]) {
      (src['deletedIds'] as Map? ?? {}).forEach((k, v) {
        if (deleted[k] == null || v > deleted[k]) deleted[k] = v;
      });
    }
    out['deletedIds'] = deleted;
    out['employees'] = empMap.values
        .where(
          (e) => !(deleted[e['id']] != null &&
              deleted[e['id']] >= (e['updatedAt'] ?? 0)),
        )
        .toList();
    final att = <String, dynamic>{};
    for (final src in [a, b]) {
      (src['attendance'] as Map? ?? {}).forEach((empId, days) {
        att[empId] ??= {};
        (days as Map).forEach((ds, rec) {
          final cur = att[empId][ds];
          if (cur == null || (rec['mtime'] ?? 0) >= (cur['mtime'] ?? 0)) {
            att[empId][ds] = rec;
          }
        });
      });
    }
    final deletedDays = <String, dynamic>{};
    for (final src in [a, b]) {
      (src['deletedDays'] as Map? ?? {}).forEach((k, v) {
        if (deletedDays[k] == null || v > deletedDays[k]) deletedDays[k] = v;
      });
    }
    out['deletedDays'] = deletedDays;
    deletedDays.forEach((k, v) {
      final parts = k.split('|');
      final rec = att[parts[0]]?[parts[1]];
      if (rec != null && !(rec['in'] != null && rec['in'] > v)) {
        (att[parts[0]] as Map).remove(parts[1]);
      }
    });
    out['attendance'] = att;
    out['nextEmp'] = max(
      (a['nextEmp'] ?? 1) as num,
      (b['nextEmp'] ?? 1) as num,
    );
    final sA = a['settings'] as Map? ?? {}, sB = b['settings'] as Map? ?? {};
    if ((sA['updatedAt'] ?? 0) != (sB['updatedAt'] ?? 0)) {
      out['settings'] =
          (sA['updatedAt'] ?? 0) > (sB['updatedAt'] ?? 0) ? sA : sB;
    } else if (a['owner'] != null && b['owner'] == null) {
      out['settings'] = sA;
    } else if (b['owner'] != null && a['owner'] == null) {
      out['settings'] = sB;
    }
    final oA = a['owner'] as Map?, oB = b['owner'] as Map?;
    out['owner'] = (oA != null && oB != null)
        ? (((oA['updatedAt'] ?? oA['createdAt'] ?? 0) as num) >=
                ((oB['updatedAt'] ?? oB['createdAt'] ?? 0) as num)
            ? oA
            : oB)
        : (oA ?? oB);
    final mA = a['meta'] as Map? ?? {}, mB = b['meta'] as Map? ?? {};
    final susp =
        ((mA['suspendedAt'] ?? 0) as num) >= ((mB['suspendedAt'] ?? 0) as num)
            ? mA
            : mB;
    out['meta'] = {
      'updatedAt': max(
        (mA['updatedAt'] ?? 0) as num,
        (mB['updatedAt'] ?? 0) as num,
      ),
      'suspended': susp['suspended'] == true,
      'suspendedAt': susp['suspendedAt'] ?? 0,
    };
    return out;
  }

  Future<bool> cloudPull() async {
    if (!cloudReady) return false;
    try {
      final r = await httpJson('GET', cloudUrl);
      if (r['status'] == 404) return true;
      if (r['status'] != 200) {
        lastError =
            'Cloud error (${r['status']}). Check Firebase rules and connection.';
        notifyListeners();
        return false;
      }
      final payload = r['json']?['fields']?['payload']?['stringValue'];
      if (payload != null) {
        final cfg = db['cloud'];
        _applyingRemote = true;
        db = mergeDb(db, jsonDecode(payload) as Map<String, dynamic>);
        db['cloud'] = cfg;
        pruneDeleted();
        save(skipSync: true);
        _applyingRemote = false;
      }
      lastError = null;
      notifyListeners();
      return true;
    } catch (_) {
      lastError = 'No internet connection.';
      notifyListeners();
      return false;
    }
  }

  Future<bool> cloudPush() async {
    if (!cloudReady) return false;
    final pulled = await cloudPull();
    if (!pulled && lastError != null && !lastError!.startsWith('No internet')) {
      return false;
    }
    try {
      final body = {
        'fields': {
          'payload': {'stringValue': jsonEncode(db)},
          'updatedAt': {
            'integerValue': DateTime.now().millisecondsSinceEpoch.toString(),
          },
          'members': {
            'arrayValue': {
              'values': membersList().map((u) => {'stringValue': u}).toList(),
            },
          },
        },
      };
      final r = await httpJson('PATCH', cloudUrl, body);
      if (r['status'] != 200) {
        lastError = 'Cloud error (${r['status']}).';
        notifyListeners();
        return false;
      }
      lastError = null;
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  void pushNow() {
    if (cloudReady) cloudPush();
  }

  void startAutoSync() {
    _syncTimer?.cancel();
    if (!cloudReady) return;
    _syncTimer = Timer.periodic(const Duration(seconds: 5), (_) => cloudPull());
  }
}

class DayCalc {
  String status = 'absent';
  bool isOff = false;
  bool onBreak = false;
  double lateMins = 0, earlyMins = 0, breakMins = 0, breakExcessMins = 0;
  bool earlyOut = false;
  double workedMins = 0, shortfallMins = 0, overtimeMins = 0, penaltyMins = 0;
  int requiredMins = 0, breakAllowance = 0;
  int? expectedOut;
}

int requiredWorkMins(Map s, Map e) {
  final shift = ((e['shiftHours'] ?? s['shiftHours'] ?? 8) as num) * 60;
  final brk = breakAllowance(s, e);
  return (s['breakInside'] == true ? shift - brk : shift).round();
}

int breakAllowance(Map s, Map e) =>
    ((e['breakMins'] ?? s['breakMins'] ?? 60) as num).round();

DayCalc calcDay(Map s, Map e, String ds, Map? rec, int nowTs) {
  final c = DayCalc();
  final dt = parseDate(ds);
  c.isOff = dt.weekday % 7 == (s['weeklyOff'] ?? 0);
  c.requiredMins = requiredWorkMins(s, e);
  c.breakAllowance = breakAllowance(s, e);
  if (ds.compareTo(todayStr()) > 0) {
    c.status = 'future';
    return c;
  }
  if (rec == null || rec['in'] == null) {
    c.status = c.isOff ? 'off' : (ds == todayStr() ? 'notyet' : 'absent');
    return c;
  }
  var breakMs = 0;
  for (final b in (rec['breaks'] as List? ?? [])) {
    final end = (b['e'] ?? nowTs) as num;
    if (end > b['s']) breakMs += (end - (b['s'] as num)).toInt();
    if (b['e'] == null) c.onBreak = true;
  }
  c.breakMins = breakMs / 60000;
  c.breakExcessMins = max(0, c.breakMins - c.breakAllowance);
  final endTs = (rec['out'] ?? nowTs) as num;
  c.workedMins = max(0, (endTs - (rec['in'] as num)) / 60000 - c.breakMins);
  final close = DateTime(dt.year, dt.month, dt.day, 21).millisecondsSinceEpoch;
  c.expectedOut = min(
    (rec['in'] as num).toInt() + (c.requiredMins + c.breakAllowance) * 60000,
    close,
  );
  if (s['fixedStart'] == true && !c.isOff) {
    final parts = (s['startTime'] ?? '10:00').toString().split(':');
    final start = DateTime(
      dt.year,
      dt.month,
      dt.day,
      int.parse(parts[0]),
      int.parse(parts[1]),
    ).millisecondsSinceEpoch;
    // Late/early belong to this day only: compare the Gate In clock time
    // against this day's fixed start, never the raw stored timestamp.
    // A record carried over from an earlier date can therefore never
    // produce hundreds of late hours for today.
    final inClock = DateTime.fromMillisecondsSinceEpoch(
      (rec['in'] as num).toInt(),
    );
    final inOnDay = DateTime(
      dt.year,
      dt.month,
      dt.day,
      inClock.hour,
      inClock.minute,
      inClock.second,
    ).millisecondsSinceEpoch;
    c.lateMins = max(
      0,
      (inOnDay - start) / 60000 - ((s['graceMins'] ?? 0) as num),
    );
    c.earlyMins = min(720, max(0, (start - inOnDay) / 60000));
    c.lateMins = min(c.lateMins, 720);
  }
  if (rec['out'] != null) {
    c.earlyOut = c.expectedOut != null && (rec['out'] as num) < c.expectedOut!;
    if (c.isOff) {
      c.overtimeMins = c.workedMins;
    } else {
      c.shortfallMins = max(0, c.requiredMins - c.workedMins);
      c.overtimeMins = max(0, c.workedMins - c.requiredMins);
    }
    c.status = 'done';
  } else {
    c.status = c.onBreak ? 'break' : 'present';
  }
  c.penaltyMins = c.isOff ? 0 : c.lateMins + c.shortfallMins;
  return c;
}

Map<String, dynamic> monthReport(Store store, Map e, String ym, int nowTs) {
  final s = store.settings;
  final p = ym.split('-').map(int.parse).toList();
  final daysInMonth = DateTime(p[0], p[1] + 1, 0).day;
  var workingDays = 0;
  for (var d = 1; d <= daysInMonth; d++) {
    final dt = DateTime(p[0], p[1], d);
    final ds = dateStrOf(dt);
    if (e['joinDate'] != null && ds.compareTo(e['joinDate']) < 0) continue;
    if (dt.weekday % 7 != (s['weeklyOff'] ?? 0)) workingDays++;
  }
  final r = <String, dynamic>{
    'ym': ym,
    'workingDays': workingDays,
    'present': 0,
    'absent': 0,
    'lateDays': 0,
    'lateMins': 0.0,
    'breakMins': 0.0,
    'workedMins': 0.0,
    'requiredMins': 0,
    'shortfallMins': 0.0,
    'overtimeMins': 0.0,
    'penaltyMins': 0.0,
    'rows': [],
  };
  final req = requiredWorkMins(s, e);
  for (var d = 1; d <= daysInMonth; d++) {
    final ds = '${p[0]}-${pad(p[1])}-${pad(d)}';
    if (e['joinDate'] != null && ds.compareTo(e['joinDate']) < 0) continue;
    if (ds.compareTo(todayStr()) > 0) continue;
    final rec = store.attOf(e['id'], ds);
    final c = calcDay(s, e, ds, rec, nowTs);
    (r['rows'] as List).add({'date': ds, 'rec': rec, 'calc': c});
    if (c.status == 'off') continue;
    if (c.status == 'absent') {
      r['absent']++;
      continue;
    }
    if (c.status == 'notyet') continue;
    r['present']++;
    if (!c.isOff) r['requiredMins'] += req;
    if (c.lateMins > 0) {
      r['lateDays']++;
      r['lateMins'] += c.lateMins;
    }
    r['breakMins'] += c.breakMins;
    r['workedMins'] += c.workedMins;
    r['shortfallMins'] += c.shortfallMins;
    r['overtimeMins'] += c.overtimeMins;
    r['penaltyMins'] += c.penaltyMins;
  }
  final salary = ((e['salary'] ?? 0) as num).toDouble();
  final perMin =
      (workingDays > 0 && req > 0) ? salary / (workingDays * req) : 0;
  final absenceEach = ((s['absencePenalty'] ?? 1000) as num).toDouble();
  final lateRate = ((s['latePenaltyPerMin'] ?? 0) as num).toDouble();
  r['salary'] = salary;
  r['absencePenaltyEach'] = absenceEach;
  r['absentDeduction'] = r['absent'] * absenceEach;
  r['penaltyAmount'] = r['shortfallMins'] * perMin +
      r['lateMins'] * (lateRate > 0 ? lateRate : perMin);
  r['overtimeAmount'] = r['overtimeMins'] * perMin;
  r['netPayable'] =
      salary - r['absentDeduction'] - r['penaltyAmount'] + r['overtimeAmount'];
  return r;
}

final store = Store();

class TapInApp extends StatelessWidget {
  const TapInApp({super.key});
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TapIn',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: 'Roboto',
        scaffoldBackgroundColor: bg,
        colorScheme: ColorScheme.fromSeed(seedColor: teal, primary: teal),
      ),
      home: const SplashScreen(),
    );
  }
}

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});
  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen> {
  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    await store.load();
    store.autoGateOutCheck();
    await Future.delayed(const Duration(milliseconds: 2400));
    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(builder: (_) => const RootScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [navy, Color(0xFF0E2A44), navy2],
          ),
        ),
        child: Stack(
          children: [
            Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TweenAnimationBuilder<double>(
                    tween: Tween(begin: 0.7, end: 1),
                    duration: const Duration(milliseconds: 800),
                    curve: Curves.easeOutBack,
                    builder: (_, v, child) =>
                        Transform.scale(scale: v, child: child),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(28),
                      child: Image.asset(
                        'assets/logo.png',
                        width: 104,
                        height: 104,
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),
                  const Text(
                    'TapIn',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 40,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.8,
                    ),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'WORKFORCE ATTENDANCE',
                    style: TextStyle(
                      color: tealLight,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 2.6,
                    ),
                  ),
                ],
              ),
            ),
            const Positioned(
              bottom: 44,
              left: 0,
              right: 0,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: 'Made by '),
                    TextSpan(
                      text: 'Muhammad Saad Jadoon',
                      style: TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white70, fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class RootScreen extends StatelessWidget {
  const RootScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: store,
      builder: (_, __) {
        if (store.session == null) return const LoginScreen();
        if (store.isAdmin) return const AdminShell();
        return const EmployeeShell();
      },
    );
  }
}

void toast(BuildContext context, String text) {
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(text, style: const TextStyle(fontWeight: FontWeight.w700)),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      backgroundColor: navy,
    ),
  );
}

Future<bool> confirmDialog(
  BuildContext context,
  String title,
  String text,
  String yes,
) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (_) => AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      title: Text(title, style: const TextStyle(fontWeight: FontWeight.w800)),
      content: Text(text),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFFC22E2E),
          ),
          onPressed: () => Navigator.pop(context, true),
          child: Text(yes),
        ),
      ],
    ),
  );
  return r == true;
}

InputDecoration fieldDeco(String hint, IconData icon) => InputDecoration(
      hintText: hint,
      prefixIcon: Icon(icon, color: const Color(0xFF8AA3B8), size: 20),
      filled: true,
      fillColor: const Color(0xFFF4F8FB),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: const BorderSide(color: Color(0xFFE4EDF4)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: const BorderSide(color: Color(0xFFE4EDF4), width: 1.5),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: const BorderSide(color: teal, width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
    );

Widget fieldLabel(String text) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 7, left: 2),
    child: Text(
      text,
      style: const TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w800,
        color: navy,
      ),
    ),
  );
}

Widget authBackdrop({required Widget child}) {
  return Scaffold(
    body: Container(
      width: double.infinity,
      height: double.infinity,
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF081426), navy, navy2],
        ),
      ),
      child: SafeArea(child: child),
    ),
  );
}

Widget authHero() {
  return Column(
    children: [
      ClipRRect(
        borderRadius: BorderRadius.circular(22),
        child: Image.asset('assets/logo.png', width: 96, height: 96),
      ),
      const SizedBox(height: 14),
      const Text(
        'TapIn',
        style: TextStyle(
          color: Colors.white,
          fontSize: 38,
          fontWeight: FontWeight.w800,
          letterSpacing: -0.6,
        ),
      ),
      const SizedBox(height: 4),
      const Text(
        'WORKFORCE ATTENDANCE',
        style: TextStyle(
          color: tealLight,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 2.4,
        ),
      ),
    ],
  );
}

Widget authSheet({
  required String title,
  required String sub,
  required List<Widget> children,
}) {
  return Container(
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(28),
      boxShadow: const [
        BoxShadow(color: Colors.black38, blurRadius: 50, offset: Offset(0, 24)),
      ],
    ),
    padding: const EdgeInsets.fromLTRB(24, 28, 24, 22),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontSize: 23,
            fontWeight: FontWeight.w800,
            color: navy,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          sub,
          style: const TextStyle(color: muted, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 20),
        ...children,
      ],
    ),
  );
}

Widget bigButton(String label, VoidCallback? onTap, {IconData? icon}) {
  return SizedBox(
    width: double.infinity,
    child: FilledButton.icon(
      onPressed: onTap,
      icon: icon == null ? const SizedBox.shrink() : Icon(icon),
      label: FittedBox(
        child: Text(
          label,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800),
        ),
      ),
      style: FilledButton.styleFrom(
        backgroundColor: teal,
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    ),
  );
}

Widget ghostButton(String label, VoidCallback onTap, {IconData? icon}) {
  return OutlinedButton.icon(
    onPressed: onTap,
    icon: icon == null ? const SizedBox.shrink() : Icon(icon, size: 19),
    label: Text(label, style: const TextStyle(fontWeight: FontWeight.w800)),
    style: OutlinedButton.styleFrom(
      foregroundColor: navy,
      padding: const EdgeInsets.symmetric(vertical: 15),
      side: const BorderSide(color: Color(0xFFE4EDF4), width: 1.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
    ),
  );
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final idCtrl = TextEditingController();
  final passCtrl = TextEditingController();
  bool showPass = false;
  bool busy = false;
  String? error;

  Future<void> signIn() async {
    final id = idCtrl.text.trim().toLowerCase();
    final pin = passCtrl.text;
    if (id.isEmpty || pin.isEmpty) {
      setState(() => error = 'Please enter your username and password.');
      return;
    }
    setState(() {
      busy = true;
      error = null;
    });
    if (store.cloudReady) {
      final owner = store.db['owner'] as Map?;
      Map? known;
      for (final e in store.employees) {
        if ((e['username'] ?? '').toString().toLowerCase() == id ||
            e['id'].toString().toLowerCase() == id ||
            (e['email'] ?? '').toString().toLowerCase() == id) {
          known = e;
        }
      }
      final authEmail = (owner != null &&
              (id == owner['username'] || id == owner['email']) &&
              owner['email'] != null)
          ? owner['email'] as String
          : (known?['authEmail'] as String?) ??
              (id.contains('@') ? id : store.authEmailFor(id));
      var authOk = false;
      try {
        await store.authSignIn(authEmail, pin);
        authOk = true;
      } catch (e) {
        final localOk = (owner != null && hashPin(pin) == owner['passHash']) ||
            store.employees.any((x) => hashPin(pin) == x['pinHash']);
        if (!localOk) {
          setState(() {
            busy = false;
            error = authErrorText(e.toString());
          });
          return;
        }
      }
      await store.cloudPull();
      if (authOk) {
        final o = store.db['owner'] as Map?;
        if (o != null &&
            authEmail == o['email'] &&
            hashPin(pin) != o['passHash']) {
          o['passHash'] = hashPin(pin);
          o['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
          store.save();
          store.pushNow();
        }
      }
    }
    final owner = store.db['owner'] as Map?;
    if (owner != null &&
        (id == owner['username'] || id == owner['email']) &&
        hashPin(pin) == owner['passHash']) {
      store.session = {'role': 'admin', 'owner': true};
      store.save(skipSync: true);
      store.startAutoSync();
      return;
    }
    Map? emp;
    for (final e in store.employees) {
      if ((e['username'] ?? '').toString().toLowerCase() == id ||
          e['id'].toString().toLowerCase() == id ||
          (e['email'] ?? '').toString().toLowerCase() == id) {
        emp = e;
      }
    }
    if (emp != null &&
        emp['active'] == true &&
        hashPin(pin) == emp['pinHash']) {
      if (emp['role'] != 'admin' && store.db['meta']?['suspended'] == true) {
        setState(() {
          busy = false;
          error =
              'Access is paused by your company administrator. Please contact your administrator.';
        });
        return;
      }
      store.session = {
        'role': emp['role'] == 'admin' ? 'admin' : 'employee',
        'empId': emp['id'],
      };
      store.save(skipSync: true);
      store.startAutoSync();
      return;
    }
    setState(() {
      busy = false;
      error = (emp != null && emp['active'] != true)
          ? 'This account has been disabled. Please contact your administrator.'
          : 'Username or password is incorrect. Please try again.';
    });
  }

  Future<void> forgot() async {
    final ctrl = TextEditingController();
    final ok = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      builder: (_) => Padding(
        padding: EdgeInsets.fromLTRB(
          24,
          24,
          24,
          24 + MediaQuery.of(context).viewInsets.bottom,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              'Reset Password',
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 8),
            const Text(
              'Enter the email of your administrator account. Firebase will send a password reset link to that email.',
              style: TextStyle(color: muted),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: ctrl,
              keyboardType: TextInputType.emailAddress,
              decoration: fieldDeco('name@gmail.com', Icons.mail_outline),
            ),
            const SizedBox(height: 16),
            bigButton(
              'Send Reset Link',
              () => Navigator.pop(context, true),
              icon: Icons.key,
            ),
            const SizedBox(height: 10),
            const Text(
              'Employees: ask your administrator to reset your password from the Employees section.',
              style: TextStyle(color: muted, fontSize: 13),
            ),
          ],
        ),
      ),
    );
    if (ok != true || !mounted) return;
    final email = ctrl.text.trim().toLowerCase();
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email)) {
      toast(context, 'Please enter a valid email address');
      return;
    }
    if (!store.cloudReady) {
      toast(context, 'Connect the cloud first, then password reset will work');
      return;
    }
    try {
      await store.authCall('sendOobCode', {
        'requestType': 'PASSWORD_RESET',
        'email': email,
      });
      if (mounted) toast(context, 'Password reset link sent to $email');
    } catch (e) {
      if (mounted) toast(context, authErrorText(e.toString()));
    }
  }

  @override
  Widget build(BuildContext context) {
    return authBackdrop(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 34, 18, 34),
        child: Column(
          children: [
            authHero(),
            const SizedBox(height: 22),
            authSheet(
              title: 'Welcome back',
              sub: 'Sign in to your company account',
              children: [
                if (error != null) ...[
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFDECEC),
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Text(
                      error!,
                      style: const TextStyle(
                        color: Color(0xFF9B1C1C),
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                ],
                TextField(
                  controller: idCtrl,
                  autocorrect: false,
                  decoration: fieldDeco(
                    'Username or email',
                    Icons.people_outline,
                  ),
                ),
                const SizedBox(height: 14),
                TextField(
                  controller: passCtrl,
                  obscureText: !showPass,
                  onSubmitted: (_) => signIn(),
                  decoration:
                      fieldDeco('Password', Icons.key_outlined).copyWith(
                    suffixIcon: IconButton(
                      icon: Icon(
                        showPass ? Icons.visibility_off : Icons.visibility,
                        color: const Color(0xFF8AA3B8),
                      ),
                      onPressed: () => setState(() => showPass = !showPass),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                bigButton(
                  busy ? 'Signing in' : 'Sign In',
                  busy ? null : signIn,
                ),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    onPressed: forgot,
                    child: const Text(
                      'Forgot password?',
                      style: TextStyle(
                        color: teal,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                ),
                const Row(
                  children: [
                    Expanded(child: Divider()),
                    Padding(
                      padding: EdgeInsets.symmetric(horizontal: 14),
                      child: Text(
                        'OR',
                        style: TextStyle(
                          color: muted,
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    Expanded(child: Divider()),
                  ],
                ),
                const SizedBox(height: 16),
                ghostButton('Create Company Account', () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const CreateScreen()),
                  );
                }, icon: Icons.business_outlined),
                const SizedBox(height: 12),
                ghostButton('Join Your Company', () {
                  Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const JoinScreen()),
                  );
                }, icon: Icons.people_outline),
              ],
            ),
            const SizedBox(height: 20),
            const Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: 'Made by '),
                  TextSpan(
                    text: 'Muhammad Saad Jadoon',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              style: TextStyle(color: Colors.white70, fontSize: 12.5),
            ),
          ],
        ),
      ),
    );
  }
}

String authErrorText(String e) {
  if (e.contains('OPERATION_NOT_ALLOWED')) {
    return 'Email/Password sign-in is not enabled in Firebase. Enable it under Authentication, Sign-in method.';
  }
  if (e.contains('INVALID_LOGIN_CREDENTIALS') ||
      e.contains('EMAIL_NOT_FOUND') ||
      e.contains('INVALID_PASSWORD')) {
    return 'Username or password is incorrect. Please try again.';
  }
  if (e.contains('EMAIL_EXISTS')) return 'This email is already registered.';
  if (e.contains('WEAK_PASSWORD')) {
    return 'Password must be at least 6 characters.';
  }
  if (e.contains('TOO_MANY_ATTEMPTS')) {
    return 'Too many attempts. Please wait a little and try again.';
  }
  return 'Sign-in failed. Please check your details and internet connection.';
}

class CreateScreen extends StatefulWidget {
  const CreateScreen({super.key});
  @override
  State<CreateScreen> createState() => _CreateScreenState();
}

class _CreateScreenState extends State<CreateScreen> {
  final company = TextEditingController();
  final name = TextEditingController();
  final username = TextEditingController();
  final email = TextEditingController();
  final pass = TextEditingController();
  final pass2 = TextEditingController();
  final industry = TextEditingController();
  final city = TextEditingController();
  final address = TextEditingController();
  final phone = TextEditingController();
  final website = TextEditingController();
  final teamSize = TextEditingController();
  String? error;

  void create() {
    final u = username.text.trim().toLowerCase();
    final em = email.text.trim().toLowerCase();
    String? err;
    if (company.text.trim().isEmpty) err = 'Please enter your company name.';
    if (name.text.trim().isEmpty) err = 'Please enter your name.';
    if (!RegExp(r'^[a-z0-9._-]{3,30}$').hasMatch(u)) {
      err =
          'Username: 3 to 30 characters, small letters, numbers, dot, dash, underscore.';
    }
    if (!RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(em)) {
      err = 'Please enter a valid email address.';
    }
    if (pass.text.length < 6) err = 'Password must be at least 6 characters.';
    if (pass.text != pass2.text) err = 'Passwords do not match.';
    if (store.db['owner'] != null) {
      err = 'A company account already exists on this phone. Please sign in.';
    }
    if (err != null) {
      setState(() => error = err);
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    (store.db['settings'] as Map)['company'] = company.text.trim();
    (store.db['settings'] as Map)['industry'] = industry.text.trim();
    (store.db['settings'] as Map)['city'] = city.text.trim();
    (store.db['settings'] as Map)['address'] = address.text.trim();
    (store.db['settings'] as Map)['phone'] = phone.text.trim();
    (store.db['settings'] as Map)['website'] = website.text.trim();
    (store.db['settings'] as Map)['teamSize'] = teamSize.text.trim();
    (store.db['settings'] as Map)['updatedAt'] = now;
    store.db['owner'] = {
      'name': name.text.trim(),
      'username': u,
      'email': em,
      'passHash': hashPin(pass.text),
      'createdAt': now,
      'updatedAt': now,
    };
    store.session = {'role': 'admin', 'owner': true};
    store.save();
    Navigator.popUntil(context, (r) => r.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    return authBackdrop(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 20, 18, 34),
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.chevron_left, color: Colors.white),
                ),
                const Text(
                  'Create Company Account',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            authSheet(
              title: 'Your company',
              sub: 'Create the owner account for your company',
              children: [
                if (error != null) ...[
                  Text(
                    error!,
                    style: const TextStyle(
                      color: Color(0xFF9B1C1C),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                TextField(
                  controller: company,
                  decoration: fieldDeco(
                    'Company name',
                    Icons.business_outlined,
                  ),
                ),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(
                      child: TextField(
                          controller: industry,
                          decoration:
                              fieldDeco('Industry', Icons.work_outline))),
                  const SizedBox(width: 12),
                  Expanded(
                      child: TextField(
                          controller: city,
                          decoration: fieldDeco('City', Icons.place_outlined))),
                ]),
                const SizedBox(height: 12),
                TextField(
                    controller: address,
                    decoration:
                        fieldDeco('Company address', Icons.home_work_outlined)),
                const SizedBox(height: 12),
                Row(children: [
                  Expanded(
                      child: TextField(
                          controller: phone,
                          keyboardType: TextInputType.phone,
                          decoration: fieldDeco(
                              'Company phone', Icons.phone_outlined))),
                  const SizedBox(width: 12),
                  Expanded(
                      child: TextField(
                          controller: teamSize,
                          keyboardType: TextInputType.number,
                          decoration:
                              fieldDeco('Team size', Icons.people_outline))),
                ]),
                const SizedBox(height: 12),
                TextField(
                    controller: website,
                    keyboardType: TextInputType.url,
                    decoration: fieldDeco('Website', Icons.language_outlined)),
                const SizedBox(height: 12),
                TextField(
                  controller: name,
                  decoration: fieldDeco('Your name', Icons.person_outline),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: username,
                  autocorrect: false,
                  decoration: fieldDeco('Username', Icons.alternate_email),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: email,
                  keyboardType: TextInputType.emailAddress,
                  decoration: fieldDeco(
                    'Email (name@gmail.com)',
                    Icons.mail_outline,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: pass,
                  obscureText: true,
                  decoration: fieldDeco('Password', Icons.key_outlined),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: pass2,
                  obscureText: true,
                  decoration: fieldDeco('Confirm password', Icons.key_outlined),
                ),
                const SizedBox(height: 18),
                bigButton('Create Company Account', create),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class JoinScreen extends StatefulWidget {
  const JoinScreen({super.key});
  @override
  State<JoinScreen> createState() => _JoinScreenState();
}

class _JoinScreenState extends State<JoinScreen> {
  final code = TextEditingController();
  final username = TextEditingController();
  final pass = TextEditingController();
  String? error;
  bool busy = false;

  Future<void> join() async {
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final data = jsonDecode(utf8.decode(base64Decode(code.text.trim())));
      store.db['cloud'] = {
        'enabled': true,
        'projectId': data['p'],
        'apiKey': data['k'],
        'companyCode': data['c'],
      };
      store.save(skipSync: true);
      final u = username.text.trim().toLowerCase();
      await store.authSignIn(store.authEmailFor(u), pass.text);
      await store.cloudPull();
      Map? emp;
      for (final e in store.employees) {
        if ((e['username'] ?? '').toString().toLowerCase() == u) emp = e;
      }
      if (emp != null &&
          emp['active'] == true &&
          hashPin(pass.text) == emp['pinHash']) {
        if (emp['role'] != 'admin' && store.db['meta']?['suspended'] == true) {
          setState(() {
            busy = false;
            error = 'Access is paused by your company administrator.';
          });
          return;
        }
        store.session = {
          'role': emp['role'] == 'admin' ? 'admin' : 'employee',
          'empId': emp['id'],
        };
        store.save(skipSync: true);
        store.startAutoSync();
        if (mounted) Navigator.popUntil(context, (r) => r.isFirst);
        return;
      }
      setState(() {
        busy = false;
        error = 'Account not found. Check your username and password.';
      });
    } catch (e) {
      setState(() {
        busy = false;
        error = 'Could not join. Check the setup code, username and password.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return authBackdrop(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(18, 20, 18, 34),
        child: Column(
          children: [
            Row(
              children: [
                IconButton(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.chevron_left, color: Colors.white),
                ),
                const Text(
                  'Join Your Company',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 20,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            authSheet(
              title: 'Join your team',
              sub: 'Paste the setup code from your administrator',
              children: [
                if (error != null) ...[
                  Text(
                    error!,
                    style: const TextStyle(
                      color: Color(0xFF9B1C1C),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                TextField(
                  controller: code,
                  maxLines: 3,
                  decoration: fieldDeco('Company setup code', Icons.qr_code_2),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: username,
                  autocorrect: false,
                  decoration: fieldDeco('Username', Icons.alternate_email),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: pass,
                  obscureText: true,
                  decoration: fieldDeco('Password', Icons.key_outlined),
                ),
                const SizedBox(height: 18),
                bigButton(
                  busy ? 'Joining' : 'Join and Sign In',
                  busy ? null : join,
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

String greeting() {
  final h = DateTime.now().hour;
  if (h < 12) return 'GOOD MORNING';
  if (h < 17) return 'GOOD AFTERNOON';
  return 'GOOD EVENING';
}

String initials(String name) {
  final p = name.trim().split(RegExp(r'\s+'));
  return (p.first[0] + (p.length > 1 ? p.last[0] : '')).toUpperCase();
}

Widget avatar(String name, {double size = 46}) {
  return Container(
    width: size,
    height: size,
    decoration: BoxDecoration(
      gradient: const LinearGradient(colors: [navy2, teal]),
      borderRadius: BorderRadius.circular(size * 0.34),
    ),
    alignment: Alignment.center,
    child: Text(
      initials(name),
      style: TextStyle(
        color: Colors.white,
        fontWeight: FontWeight.w800,
        fontSize: size * 0.36,
      ),
    ),
  );
}

Widget dateBadge() {
  final d = DateTime.now();
  const months = [
    'JAN',
    'FEB',
    'MAR',
    'APR',
    'MAY',
    'JUN',
    'JUL',
    'AUG',
    'SEP',
    'OCT',
    'NOV',
    'DEC',
  ];
  return Column(
    children: [
      Text(
        '${d.day}',
        style: const TextStyle(
          color: Colors.white,
          fontSize: 22,
          fontWeight: FontWeight.w800,
        ),
      ),
      Text(
        months[d.month - 1],
        style: const TextStyle(
          color: tealLight,
          fontSize: 10.5,
          fontWeight: FontWeight.w800,
          letterSpacing: 1,
        ),
      ),
    ],
  );
}

class RingPainter extends CustomPainter {
  final double value;
  const RingPainter(this.value);
  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 10;
    final bgPaint = Paint()
      ..color = Colors.white24
      ..style = PaintingStyle.stroke
      ..strokeWidth = 16;
    canvas.drawCircle(center, radius, bgPaint);
    final fgPaint = Paint()
      ..color = const Color(0xFF14B8A6)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 16
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -1.5708,
      6.2832 * value,
      false,
      fgPaint,
    );
  }

  @override
  bool shouldRepaint(RingPainter oldDelegate) => oldDelegate.value != value;
}

Widget dashHead(String name, String sub) {
  return Container(
    width: double.infinity,
    padding: const EdgeInsets.fromLTRB(22, 22, 22, 14),
    decoration: BoxDecoration(
      gradient: const LinearGradient(
        colors: [navy, navy2],
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
      ),
      borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
      boxShadow: const [
        BoxShadow(
          color: Color(0x330B2440),
          blurRadius: 30,
          offset: Offset(0, 14),
        ),
      ],
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                greeting().toUpperCase(),
                style: const TextStyle(
                  color: Color(0xFF5EEAD4),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 1.1,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                name,
                style: const TextStyle(
                  fontSize: 30,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                  letterSpacing: -0.6,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                sub,
                style: const TextStyle(
                  color: Color(0xFFC7D8E4),
                  fontWeight: FontWeight.w600,
                  fontSize: 14,
                ),
              ),
            ],
          ),
        ),
        dateBadge(),
      ],
    ),
  );
}

Widget card({required Widget child, bool navyCard = false}) {
  return Container(
    margin: const EdgeInsets.only(bottom: 18),
    padding: const EdgeInsets.all(22),
    decoration: BoxDecoration(
      gradient: navyCard ? const LinearGradient(colors: [navy, navy2]) : null,
      color: navyCard ? null : Colors.white,
      borderRadius: BorderRadius.circular(26),
      boxShadow: const [
        BoxShadow(
          color: Color(0x120B2440),
          blurRadius: 30,
          offset: Offset(0, 12),
        ),
      ],
    ),
    child: child,
  );
}

Widget sectionTitle(
  IconData icon,
  Color color,
  String title,
  String sub, {
  bool onNavy = false,
}) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Row(
      children: [
        Container(
          width: 44,
          height: 44,
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(icon, color: onNavy ? tealLight : color),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontSize: 17.5,
                  fontWeight: FontWeight.w800,
                  color: onNavy ? Colors.white : navy,
                ),
              ),
              Text(
                sub,
                style: TextStyle(
                  fontSize: 12.5,
                  color: onNavy ? Colors.white70 : muted,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

Widget statusPill(String text, Color color) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
    decoration: BoxDecoration(
      color: color.withValues(alpha: 0.13),
      borderRadius: BorderRadius.circular(99),
    ),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 7,
          height: 7,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 6),
        Text(
          text,
          style: TextStyle(
            color: color,
            fontSize: 11.5,
            fontWeight: FontWeight.w800,
          ),
        ),
      ],
    ),
  );
}

List<Map<String, dynamic>> importantAlerts() {
  final alerts = <Map<String, dynamic>>[];
  final ds = todayStr();
  if (store.lastError != null && store.cloudReady) {
    alerts.add({
      'icon': Icons.cloud_off,
      'color': const Color(0xFFC22E2E),
      'title': 'Cloud sync problem',
      'sub': store.lastError,
    });
  }
  if (store.db['meta']?['suspended'] == true) {
    alerts.add({
      'icon': Icons.shield_outlined,
      'color': const Color(0xFFC22E2E),
      'title': 'Company access is paused',
      'sub': 'Employees cannot mark attendance right now.',
    });
  }
  for (final e in store.visibleEmployees().where(
        (e) => e['active'] == true && e['role'] != 'admin',
      )) {
    final rec = store.attOf(e['id'], ds);
    final c = calcDay(
      store.settings,
      e,
      ds,
      rec,
      DateTime.now().millisecondsSinceEpoch,
    );
    if (c.lateMins > 0) {
      alerts.add({
        'icon': Icons.schedule,
        'color': const Color(0xFFD97706),
        'title': '${e['name']} arrived late',
        'sub': '${fmtDur(c.lateMins)} late today.',
      });
    }
    if (c.status == 'absent') {
      alerts.add({
        'icon': Icons.close,
        'color': const Color(0xFFC22E2E),
        'title': '${e['name']} is absent today',
        'sub':
            'Absence penalty of ${fmtMoney(store.settings['absencePenalty'] ?? 1000, store.settings['currency'])} will apply.',
      });
    }
    if (c.onBreak && c.breakMins > c.breakAllowance) {
      alerts.add({
        'icon': Icons.coffee_outlined,
        'color': const Color(0xFFD97706),
        'title': '${e['name']} is over break time',
        'sub':
            '${fmtDur(c.breakMins - c.breakAllowance)} over the break allowance.',
      });
    }
  }
  return alerts;
}

void showNotifications(BuildContext context) {
  final alerts = importantAlerts();
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (_) => DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.65,
      builder: (_, ctrl) => ListView(
        controller: ctrl,
        padding: const EdgeInsets.fromLTRB(24, 24, 24, 30),
        children: [
          const Text(
            'Notifications',
            style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
          ),
          const SizedBox(height: 16),
          if (alerts.isEmpty)
            const ListTile(
              title: Text(
                'All clear',
                style: TextStyle(fontWeight: FontWeight.w800),
              ),
              subtitle: Text('No important alerts right now.'),
            ),
          for (final a in alerts)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: (a['color'] as Color).withValues(alpha: 0.13),
                  borderRadius: BorderRadius.circular(13),
                ),
                child: Icon(a['icon'], color: a['color']),
              ),
              title: Text(
                a['title'],
                style: const TextStyle(fontWeight: FontWeight.w800),
              ),
              subtitle: Text(a['sub']),
            ),
        ],
      ),
    ),
  );
}

PreferredSizeWidget topBar(BuildContext context, String userName) {
  final count = store.isAdmin ? importantAlerts().length : 0;
  return AppBar(
    backgroundColor: Colors.white.withValues(alpha: 0.94),
    elevation: 0,
    titleSpacing: 0,
    title: Row(
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Image.asset('assets/logo.png', width: 36, height: 36),
        ),
        const SizedBox(width: 10),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'TapIn',
              style: TextStyle(
                color: navy,
                fontSize: 17,
                fontWeight: FontWeight.w800,
              ),
            ),
            Text(
              store.settings['company'] ?? 'Attendance Management',
              style: const TextStyle(
                color: muted,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ],
    ),
    actions: [
      Container(
        margin: const EdgeInsets.only(right: 2),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: const Color(0xFFE3F4EA),
          borderRadius: BorderRadius.circular(99),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.circle, size: 8, color: Color(0xFF178A52)),
            SizedBox(width: 5),
            Text(
              'Live',
              style: TextStyle(
                color: Color(0xFF178A52),
                fontSize: 12,
                fontWeight: FontWeight.w800,
              ),
            ),
          ],
        ),
      ),
      Stack(
        children: [
          IconButton(
            onPressed: () => showNotifications(context),
            icon: const Icon(Icons.notifications_none, color: navy),
          ),
          if (count > 0)
            Positioned(
              right: 6,
              top: 6,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: const Color(0xFFC22E2E),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  '$count',
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 10.5,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
        ],
      ),
      Padding(
        padding: const EdgeInsets.only(right: 14),
        child: avatar(userName, size: 38),
      ),
    ],
  );
}

Widget appDrawer(
  BuildContext context,
  String name,
  String username,
  String role,
  int index,
  ValueChanged<int> onTap,
  List<(IconData, String)> items,
) {
  return Drawer(
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.horizontal(right: Radius.circular(28)),
    ),
    child: Column(
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.fromLTRB(22, 54, 22, 24),
          decoration: const BoxDecoration(
            gradient: LinearGradient(colors: [navy, navy2]),
          ),
          child: Row(
            children: [
              avatar(name, size: 54),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Text(
                      '@$username',
                      style: const TextStyle(color: Colors.white70),
                    ),
                    Text(role, style: const TextStyle(color: tealLight)),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        for (var i = 0; i < items.length; i++)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
            child: ListTile(
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(14),
              ),
              tileColor: index == i ? const Color(0xFFE4F3F2) : null,
              leading: Icon(items[i].$1, color: index == i ? teal : muted),
              title: Text(
                items[i].$2,
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  color: index == i ? const Color(0xFF0B5C60) : navy,
                ),
              ),
              onTap: () {
                Navigator.pop(context);
                onTap(i);
              },
            ),
          ),
        const Spacer(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: ListTile(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
            ),
            leading: const Icon(Icons.logout, color: Color(0xFFC22E2E)),
            title: const Text(
              'Sign Out',
              style: TextStyle(
                fontWeight: FontWeight.w800,
                color: Color(0xFFC22E2E),
              ),
            ),
            onTap: () async {
              Navigator.pop(context);
              final ok = await confirmDialog(
                context,
                'Sign out?',
                'You will need to sign in again to use TapIn.',
                'Sign Out',
              );
              if (ok) {
                store.session = null;
                store.auth = null;
                store.save(skipSync: true);
              }
            },
          ),
        ),
        const Divider(height: 1, indent: 22, endIndent: 22),
        const Padding(
          padding: EdgeInsets.fromLTRB(22, 16, 22, 26),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'TapIn',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w800,
                    color: navy,
                  ),
                ),
                SizedBox(height: 3),
                Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: 'Made by '),
                      TextSpan(
                        text: 'Muhammad Saad Jadoon',
                        style: TextStyle(
                          color: navy,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                  style: TextStyle(color: muted, fontSize: 13),
                ),
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

Widget bottomNav(
  int index,
  ValueChanged<int> onTap,
  List<(IconData, String)> items,
) {
  return NavigationBar(
    selectedIndex: index,
    onDestinationSelected: onTap,
    backgroundColor: Colors.white.withValues(alpha: 0.96),
    indicatorColor: const Color(0xFFE4F3F2),
    destinations: [
      for (final i in items)
        NavigationDestination(icon: Icon(i.$1), label: i.$2),
    ],
  );
}

class AdminShell extends StatefulWidget {
  const AdminShell({super.key});
  @override
  State<AdminShell> createState() => _AdminShellState();
}

class _AdminShellState extends State<AdminShell> {
  int index = 0;
  static const items = [
    (Icons.home_outlined, 'Dashboard'),
    (Icons.people_outline, 'Employees'),
    (Icons.bar_chart_outlined, 'Reports'),
    (Icons.tune_outlined, 'Settings'),
  ];

  @override
  Widget build(BuildContext context) {
    final owner = store.db['owner'] as Map?;
    final me =
        store.isOwner ? owner : store.empById(store.session?['empId'] ?? '');
    final name = (me?['name'] ?? 'Administrator').toString();
    final username = (me?['username'] ?? '').toString();
    final pages = [
      const AdminDashboard(),
      const EmployeesScreen(),
      const AdminReports(),
      const SettingsScreen(),
    ];
    return PopScope(
      canPop: index == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => index = 0);
      },
      child: Scaffold(
        appBar: topBar(context, name),
        drawer: appDrawer(
          context,
          name,
          username,
          store.isOwner ? 'Owner' : 'Administrator',
          index,
          (i) => setState(() => index = i),
          items,
        ),
        body:
            AnimatedBuilder(animation: store, builder: (_, __) => pages[index]),
        bottomNavigationBar: bottomNav(
          index,
          (i) => setState(() => index = i),
          items,
        ),
      ),
    );
  }
}

class AdminDashboard extends StatelessWidget {
  const AdminDashboard({super.key});

  @override
  Widget build(BuildContext context) {
    store.autoGateOutCheck();
    final owner = store.db['owner'] as Map?;
    final me =
        store.isOwner ? owner : store.empById(store.session?['empId'] ?? '');
    final ds = todayStr();
    final active = store
        .visibleEmployees()
        .where((e) => e['active'] == true && e['role'] != 'admin')
        .toList();
    var present = 0, absent = 0, onBreak = 0, late = 0;
    for (final e in active) {
      final rec = store.attOf(e['id'], ds);
      final c = calcDay(
        store.settings,
        e,
        ds,
        rec,
        DateTime.now().millisecondsSinceEpoch,
      );
      if (rec != null && rec['in'] != null) {
        present++;
      } else {
        absent++;
      }
      if (c.onBreak) onBreak++;
      if (c.lateMins > 0) late++;
    }
    final pct = active.isEmpty ? 0 : (present / active.length * 100).round();
    final today = DateTime.now();
    final dateLabel = '${[
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday'
    ][today.weekday - 1]}, ${today.day} ${[
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December'
    ][today.month - 1]} ${today.year}';
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        dashHead(
          (me?['name'] ?? 'Administrator').toString(),
          '$dateLabel\n${store.settings['company']}',
        ),
        Container(
          margin: const EdgeInsets.only(bottom: 18),
          padding: const EdgeInsets.fromLTRB(22, 4, 22, 22),
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              colors: [navy, navy2],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.vertical(bottom: Radius.circular(28)),
          ),
          child: Column(
            children: [
              const Divider(color: Colors.white24, height: 24),
              sectionTitle(
                Icons.people_outline,
                teal,
                'Today at a Glance',
                '$present of ${active.length} employees present  •  Shift ${store.settings['startTime']}  •  Gate 9 AM to 9 PM',
                onNavy: true,
              ),
              Row(
                children: [
                  SizedBox(
                    width: 152,
                    height: 152,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        CustomPaint(
                          size: const Size(152, 152),
                          painter: RingPainter(pct / 100),
                        ),
                        Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              '$pct%',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 36,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                            const Text(
                              'Present',
                              style: TextStyle(
                                color: tealLight,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 22),
                  Expanded(
                    child: Column(
                      children: [
                        _sumRow(const Color(0xFF2ECC71), 'Present', present),
                        _sumRow(const Color(0xFFFF6B6B), 'Not Arrived', absent),
                        _sumRow(const Color(0xFFF5A623), 'On Break', onBreak),
                        _sumRow(const Color(0xFF5DADE2), 'Late', late),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
        card(
          child: Column(
            children: [
              sectionTitle(
                Icons.refresh,
                const Color(0xFF178A52),
                'Live Activity',
                'Every update from your team, as it happens',
              ),
              if (active.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(18),
                  child: Text(
                    'No employees yet',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                )
              else
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 12,
                    mainAxisSpacing: 12,
                    childAspectRatio: 0.92,
                  ),
                  itemCount: active.length,
                  itemBuilder: (_, i) {
                    final e = active[i];
                    final rec = store.attOf(e['id'], ds);
                    final c = calcDay(
                      store.settings,
                      e,
                      ds,
                      rec,
                      DateTime.now().millisecondsSinceEpoch,
                    );
                    final (label, color) = rec == null || rec['in'] == null
                        ? ('Not arrived', muted)
                        : c.onBreak
                            ? ('On break', const Color(0xFFD97706))
                            : rec['out'] != null
                                ? ('Gate Out done', navy2)
                                : ('Present', const Color(0xFF178A52));
                    return InkWell(
                      borderRadius: BorderRadius.circular(20),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => UserActivityScreen(id: e['id']),
                        ),
                      ),
                      child: Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF5F9FB),
                          borderRadius: BorderRadius.circular(20),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            avatar(e['name']),
                            const SizedBox(height: 10),
                            Text(
                              e['name'],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontWeight: FontWeight.w800,
                                color: navy,
                              ),
                            ),
                            const SizedBox(height: 7),
                            statusPill(label, color),
                            const SizedBox(height: 7),
                            Text(
                              fmtTime((rec?['out'] ?? rec?['in']) as int?),
                              style: const TextStyle(
                                color: muted,
                                fontWeight: FontWeight.w700,
                                fontSize: 12.5,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
        card(
          child: Column(
            children: [
              sectionTitle(
                Icons.people_outline,
                navy,
                "Today's Team",
                'Tap a person for their full report',
              ),
              if (active.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(18),
                  child: Text(
                    'No employees yet',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
              for (final e in active)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: avatar(e['name']),
                  title: Text(
                    e['name'],
                    style: const TextStyle(fontWeight: FontWeight.w800),
                  ),
                  subtitle: Text(
                    '${e['department'] ?? ''}  ${fmtTime(store.attOf(e['id'], ds)?['in'] as int?)}',
                  ),
                  trailing: const Icon(Icons.chevron_right, color: muted),
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) => EmployeeDetail(id: e['id']),
                    ),
                  ),
                ),
            ],
          ),
        ),
        card(
          child: Column(
            children: [
              sectionTitle(
                Icons.bar_chart_outlined,
                navy,
                'Last 7 Days',
                'Employees present each day',
              ),
              SizedBox(
                height: 130,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    for (var back = 6; back >= 0; back--)
                      Expanded(
                        child: Builder(
                          builder: (_) {
                            final d = DateTime(
                              today.year,
                              today.month,
                              today.day - back,
                            );
                            final dstr = dateStrOf(d);
                            final count = active
                                .where(
                                  (e) =>
                                      store.attOf(e['id'], dstr)?['in'] != null,
                                )
                                .length;
                            final ratio =
                                active.isEmpty ? 0.0 : count / active.length;
                            return Column(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                Text(
                                  '$count',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w800,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Container(
                                  width: 26,
                                  height: 12 + ratio * 72,
                                  decoration: BoxDecoration(
                                    gradient: const LinearGradient(
                                      begin: Alignment.topCenter,
                                      end: Alignment.bottomCenter,
                                      colors: [Color(0xFF14B8A6), teal],
                                    ),
                                    borderRadius: const BorderRadius.vertical(
                                      top: Radius.circular(8),
                                      bottom: Radius.circular(4),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  [
                                    'Mon',
                                    'Tue',
                                    'Wed',
                                    'Thu',
                                    'Fri',
                                    'Sat',
                                    'Sun',
                                  ][d.weekday - 1],
                                  style: const TextStyle(
                                    color: muted,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _sumRow(Color color, String label, int value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 10),
          Text(label, style: const TextStyle(color: Colors.white70)),
          const Spacer(),
          Text(
            '$value',
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w800,
            ),
          ),
        ],
      ),
    );
  }
}

class UserActivityScreen extends StatelessWidget {
  final String id;
  const UserActivityScreen({super.key, required this.id});
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: store,
      builder: (_, __) {
        final e = store.empById(id);
        if (e == null) {
          return const Scaffold(body: Center(child: Text('Not found')));
        }
        final ds = todayStr();
        final rec = store.attOf(id, ds);
        final c = calcDay(
          store.settings,
          e,
          ds,
          rec,
          DateTime.now().millisecondsSinceEpoch,
        );
        final events = <(String, int, IconData, Color)>[];
        if (rec?['in'] != null) {
          events.add((
            'Gate In',
            rec!['in'],
            Icons.check,
            const Color(0xFF178A52),
          ));
        }
        for (final b in (rec?['breaks'] as List? ?? [])) {
          if (b['s'] != null) {
            events.add((
              'Started break',
              b['s'],
              Icons.coffee_outlined,
              const Color(0xFFD97706),
            ));
          }
          if (b['e'] != null) {
            events.add((
              'Returned from break',
              b['e'],
              Icons.coffee_outlined,
              const Color(0xFFD97706),
            ));
          }
        }
        if (rec?['out'] != null) {
          events.add((
            'Gate Out${rec!['autoOut'] == true ? ' (automatic)' : ''}',
            rec['out'],
            Icons.logout,
            navy2,
          ));
        }
        return Scaffold(
          appBar: AppBar(
            backgroundColor: bg,
            elevation: 0,
            foregroundColor: navy,
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  e['name'],
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
                const Text(
                  'Live activity for today',
                  style: TextStyle(fontSize: 12.5, color: muted),
                ),
              ],
            ),
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
            children: [
              card(
                child: events.isEmpty
                    ? const Padding(
                        padding: EdgeInsets.all(18),
                        child: Text(
                          'No activity yet today',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                      )
                    : Column(
                        children: [
                          for (final x in events)
                            ListTile(
                              contentPadding: EdgeInsets.zero,
                              leading: Container(
                                width: 38,
                                height: 38,
                                decoration: BoxDecoration(
                                  color: x.$4.withValues(alpha: 0.13),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Icon(x.$3, color: x.$4, size: 19),
                              ),
                              title: Text(
                                x.$1,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                              trailing: Text(
                                fmtTime(x.$2),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w800,
                                  color: navy,
                                ),
                              ),
                            ),
                        ],
                      ),
              ),
              statGrid([
                (Icons.schedule, teal, fmtDur(c.workedMins), 'WORKED TODAY'),
                (
                  Icons.coffee_outlined,
                  const Color(0xFFD97706),
                  fmtDur(c.breakMins),
                  'BREAK TODAY',
                ),
                (
                  Icons.logout,
                  navy2,
                  fmtTime(c.expectedOut),
                  'EXPECTED GATE OUT',
                ),
                (
                  Icons.warning_amber_outlined,
                  c.penaltyMins > 0
                      ? const Color(0xFFC22E2E)
                      : const Color(0xFF178A52),
                  fmtDur(c.penaltyMins),
                  'PENALTY TODAY',
                ),
              ]),
              ghostButton('View Full Report', () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => EmployeeDetail(id: id)),
                );
              }),
            ],
          ),
        );
      },
    );
  }
}

Widget statGrid(List<(IconData, Color, String, String)> stats) {
  return GridView.builder(
    shrinkWrap: true,
    physics: const NeverScrollableScrollPhysics(),
    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
      crossAxisCount: 2,
      crossAxisSpacing: 14,
      mainAxisSpacing: 14,
      childAspectRatio: 1.25,
    ),
    itemCount: stats.length,
    itemBuilder: (_, i) {
      final s = stats[i];
      return Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(20),
          boxShadow: const [
            BoxShadow(
              color: Color(0x120B2440),
              blurRadius: 24,
              offset: Offset(0, 10),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                color: s.$2.withValues(alpha: 0.13),
                borderRadius: BorderRadius.circular(13),
              ),
              child: Icon(s.$1, color: s.$2),
            ),
            const Spacer(),
            Text(
              s.$3,
              style: const TextStyle(
                fontSize: 19,
                fontWeight: FontWeight.w800,
                color: navy,
              ),
            ),
            Text(
              s.$4,
              style: const TextStyle(
                fontSize: 11,
                fontWeight: FontWeight.w800,
                color: muted,
                letterSpacing: 0.5,
              ),
            ),
          ],
        ),
      );
    },
  );
}

class EmployeesScreen extends StatefulWidget {
  const EmployeesScreen({super.key});
  @override
  State<EmployeesScreen> createState() => _EmployeesScreenState();
}

class _EmployeesScreenState extends State<EmployeesScreen> {
  String query = '';
  @override
  Widget build(BuildContext context) {
    final list = store.visibleEmployees().where((e) {
      final q = query.toLowerCase();
      return q.isEmpty ||
          e['name'].toString().toLowerCase().contains(q) ||
          (e['username'] ?? '').toString().contains(q) ||
          (e['department'] ?? '').toString().toLowerCase().contains(q) ||
          e['id'].toString().toLowerCase().contains(q);
    }).toList();
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Employees',
                    style: TextStyle(
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                      color: navy,
                    ),
                  ),
                  Text(
                    '${store.visibleEmployees().length} accounts, you create and control every account',
                    style: const TextStyle(color: muted),
                  ),
                ],
              ),
            ),
            FilledButton.icon(
              onPressed: () => employeeForm(context),
              icon: const Icon(Icons.add, size: 18),
              label: const Text('Add'),
              style: FilledButton.styleFrom(
                backgroundColor: teal,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(14),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 16),
        TextField(
          onChanged: (v) => setState(() => query = v),
          decoration: fieldDeco(
            'Search name, username, department',
            Icons.search,
          ),
        ),
        const SizedBox(height: 16),
        card(
          child: list.isEmpty
              ? const Padding(
                  padding: EdgeInsets.all(18),
                  child: Text(
                    'No employees yet',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                )
              : Column(
                  children: [
                    for (final e in list)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: avatar(e['name']),
                        title: Text(
                          '${e['name']}${e['active'] == true ? '' : '  (Disabled)'}',
                          style: const TextStyle(fontWeight: FontWeight.w800),
                        ),
                        subtitle: Text(
                          '@${e['username'] ?? ''}  ${e['id']}${e['department'] != null && e['department'] != '' ? '  ${e['department']}' : ''}\n${(e['salary'] ?? 0) > 0 ? 'Salary ${fmtMoney(e['salary'], store.settings['currency'])}' : 'Salary not set'}',
                        ),
                        isThreeLine: true,
                        trailing: const Icon(Icons.chevron_right, color: muted),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => EmployeeDetail(id: e['id']),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}

Future<void> employeeForm(BuildContext context, {Map? existing}) async {
  final name = TextEditingController(text: existing?['name'] ?? '');
  final username = TextEditingController(text: existing?['username'] ?? '');
  final pass = TextEditingController();
  final email = TextEditingController(text: existing?['email'] ?? '');
  final phone = TextEditingController(text: existing?['phone'] ?? '');
  final dept = TextEditingController(text: existing?['department'] ?? '');
  final desig = TextEditingController(text: existing?['designation'] ?? '');
  final salary = TextEditingController(
    text: existing?['salary']?.toString() ?? '',
  );
  await showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => Padding(
      padding: EdgeInsets.fromLTRB(
        24,
        24,
        24,
        24 + MediaQuery.of(ctx).viewInsets.bottom,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              existing == null ? 'Add Employee' : 'Edit Employee',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            const SizedBox(height: 6),
            const Text(
              'Create the account here, then give the employee their username and password.',
              style: TextStyle(color: muted),
            ),
            const SizedBox(height: 18),
            TextField(
              controller: name,
              decoration: fieldDeco('Full name', Icons.person_outline),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: username,
              autocorrect: false,
              decoration: fieldDeco('Username', Icons.alternate_email),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: pass,
              obscureText: true,
              decoration: fieldDeco(
                existing == null
                    ? 'Password (at least 6 characters)'
                    : 'New password (leave blank to keep)',
                Icons.key_outlined,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: email,
              keyboardType: TextInputType.emailAddress,
              decoration: fieldDeco(
                'Email (name@gmail.com)',
                Icons.mail_outline,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: phone,
              keyboardType: TextInputType.phone,
              decoration: fieldDeco('Phone', Icons.phone_outlined),
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: dept,
                    decoration: fieldDeco('Department', Icons.work_outline),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: TextField(
                    controller: desig,
                    decoration: fieldDeco('Designation', Icons.badge_outlined),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: salary,
                    keyboardType: TextInputType.number,
                    decoration: fieldDeco(
                      'Monthly salary',
                      Icons.payments_outlined,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: InputDecorator(
                    decoration: fieldDeco('Role', Icons.shield_outlined),
                    child: const Text(
                      'Employee',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 18),
            bigButton(
              existing == null ? 'Create Account' : 'Save Changes',
              () async {
                final u = username.text.trim().toLowerCase();
                if (name.text.trim().isEmpty ||
                    !RegExp(r'^[a-z0-9._-]{3,30}$').hasMatch(u)) {
                  toast(ctx, 'Please enter a name and a valid username');
                  return;
                }
                final taken = (store.db['owner']?['username'] == u) ||
                    store.employees.any(
                      (e) =>
                          e['id'] != existing?['id'] &&
                          (e['username'] ?? '').toString().toLowerCase() == u,
                    );
                if (taken) {
                  toast(ctx, 'This username is already taken');
                  return;
                }
                if (existing == null && pass.text.length < 6) {
                  toast(ctx, 'Password must be at least 6 characters');
                  return;
                }
                final now = DateTime.now().millisecondsSinceEpoch;
                Map<String, dynamic> emp;
                if (existing == null) {
                  final id =
                      'EMP${(store.db['nextEmp'] as num).toInt().toString().padLeft(3, '0')}';
                  store.db['nextEmp'] = (store.db['nextEmp'] as num) + 1;
                  emp = {
                    'id': id,
                    'role': 'employee',
                    'active': true,
                    'joinDate': todayStr(),
                    'pinHash': hashPin(pass.text),
                  };
                  store.employees.add(emp);
                } else {
                  emp = store.employees.firstWhere(
                    (e) => e['id'] == existing['id'],
                  );
                }
                emp['name'] = name.text.trim();
                emp['username'] = u;
                emp['email'] = email.text.trim().toLowerCase();
                emp['phone'] = phone.text.trim();
                emp['department'] = dept.text.trim();
                emp['designation'] = desig.text.trim();
                emp['salary'] = num.tryParse(salary.text) ?? 0;
                emp['updatedAt'] = now;
                if (pass.text.isNotEmpty) emp['pinHash'] = hashPin(pass.text);
                store.save();
                if (store.cloudReady &&
                    (existing == null || pass.text.isNotEmpty)) {
                  await createEmployeeAuth(emp, pass.text);
                  store.save();
                }
                store.pushNow();
                if (ctx.mounted) Navigator.pop(ctx);
                if (context.mounted) {
                  toast(
                    context,
                    existing == null
                        ? 'Employee created: $u'
                        : 'Employee profile saved',
                  );
                }
              },
            ),
            const SizedBox(height: 10),
            ghostButton('Cancel', () => Navigator.pop(ctx)),
          ],
        ),
      ),
    ),
  );
}

Future<void> createEmployeeAuth(Map emp, String pin) async {
  final savedAuth = store.auth;
  var email = store.authEmailFor(emp['username']);
  try {
    await store.authSignUp(email, pin);
  } catch (e) {
    if (e.toString().contains('EMAIL_EXISTS')) {
      try {
        await store.authSignIn(email, pin);
      } catch (_) {
        email =
            '${emp['username']}.${DateTime.now().millisecondsSinceEpoch}@${(store.db['cloud'] as Map)['companyCode']}.tapin.app';
        await store.authSignUp(email, pin);
      }
    } else {
      rethrow;
    }
  }
  emp['authUid'] = store.auth?['uid'];
  emp['authEmail'] = email;
  store.auth = savedAuth;
}

class EmployeeDetail extends StatefulWidget {
  final String id;
  const EmployeeDetail({super.key, required this.id});
  @override
  State<EmployeeDetail> createState() => _EmployeeDetailState();
}

class _EmployeeDetailState extends State<EmployeeDetail> {
  String ym = todayStr().substring(0, 7);

  void shiftMonth(int by) {
    final p = ym.split('-').map(int.parse).toList();
    final d = DateTime(p[0], p[1] + by);
    setState(() => ym = '${d.year}-${pad(d.month)}');
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: store,
      builder: (_, __) {
        final e = store.empById(widget.id);
        if (e == null) {
          return const Scaffold(body: Center(child: Text('Not found')));
        }
        final r = monthReport(
          store,
          e,
          ym,
          DateTime.now().millisecondsSinceEpoch,
        );
        final cur = store.settings['currency'];
        return Scaffold(
          appBar: AppBar(
            backgroundColor: bg,
            elevation: 0,
            foregroundColor: navy,
            title: Text(
              e['name'],
              style: const TextStyle(fontWeight: FontWeight.w800),
            ),
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
            children: [
              card(
                child: Column(
                  children: [
                    Row(
                      children: [
                        avatar(e['name'], size: 58),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                e['name'],
                                style: const TextStyle(
                                  fontSize: 19,
                                  fontWeight: FontWeight.w800,
                                  color: navy,
                                ),
                              ),
                              Text(
                                '@${e['username'] ?? ''}  ${e['id']}${e['department'] != null && e['department'] != '' ? '  ${e['department']}' : ''}',
                                style: const TextStyle(color: muted),
                              ),
                              Text(
                                e['active'] == true ? 'Active' : 'Disabled',
                                style: TextStyle(
                                  color: e['active'] == true
                                      ? const Color(0xFF178A52)
                                      : const Color(0xFFC22E2E),
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        Expanded(
                          child: ghostButton('Edit', () {
                            employeeForm(context, existing: e);
                          }, icon: Icons.edit_outlined),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: ghostButton(
                            e['active'] == true ? 'Disable' : 'Enable',
                            () {
                              final emp = store.employees.firstWhere(
                                (x) => x['id'] == e['id'],
                              );
                              emp['active'] = emp['active'] != true;
                              emp['updatedAt'] =
                                  DateTime.now().millisecondsSinceEpoch;
                              store.save();
                              store.pushNow();
                            },
                            icon: Icons.block_outlined,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              Row(
                children: [
                  IconButton(
                    onPressed: () => shiftMonth(-1),
                    icon: const Icon(Icons.chevron_left),
                  ),
                  Expanded(
                    child: Text(
                      monthLabel(ym),
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => shiftMonth(1),
                    icon: const Icon(Icons.chevron_right),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              card(child: reportTotals(r, cur)),
              card(
                child: Column(
                  children: [
                    sectionTitle(
                      Icons.calendar_month_outlined,
                      teal,
                      'Calendar',
                      'Tap any date for its full report',
                    ),
                    calendarGrid(context, e, ym),
                  ],
                ),
              ),
              correctionCard(context, e),
              ghostButton('Download Month Report (PDF)', () {
                exportEmployeePdf(context, e, ym);
              }, icon: Icons.description_outlined),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () async {
                  final ok = await confirmDialog(
                    context,
                    'Delete ${e['name']}?',
                    '${e['name']} and all of their attendance records will be permanently deleted. This cannot be undone.',
                    'Delete Permanently',
                  );
                  if (!ok) return;
                  store.employees.removeWhere((x) => x['id'] == e['id']);
                  (store.db['attendance'] as Map).remove(e['id']);
                  (store.db['deletedIds'] as Map)[e['id']] =
                      DateTime.now().millisecondsSinceEpoch;
                  store.save();
                  store.pushNow();
                  if (context.mounted) {
                    Navigator.pop(context);
                    toast(context, 'Employee deleted');
                  }
                },
                icon: const Icon(Icons.delete_outline),
                label: const Text(
                  'Delete Employee Permanently',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFC22E2E),
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

Widget kv(String label, String value) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 10),
    child: Row(
      children: [
        Expanded(
          child: Text(label, style: const TextStyle(color: muted)),
        ),
        Text(
          value,
          style: const TextStyle(fontWeight: FontWeight.w800, color: navy),
        ),
      ],
    ),
  );
}

Widget reportTotals(Map r, String cur) {
  return Column(
    children: [
      kv('Working Days', '${r['workingDays']}'),
      kv('Present / Absent', '${r['present']} / ${r['absent']}'),
      kv('Late Days', '${r['lateDays']} (${fmtDur(r['lateMins'])})'),
      kv(
        'Total Worked',
        '${fmtDur(r['workedMins'])} of ${fmtDur(r['requiredMins'])}',
      ),
      kv('Total Penalty Time', fmtDur(r['penaltyMins'])),
      kv(
        'Absence Penalty (${r['absent']} x ${fmtMoney(r['absencePenaltyEach'], cur)})',
        '- ${fmtMoney(r['absentDeduction'], cur)}',
      ),
      if ((r['salary'] as num) > 0) ...[
        kv('Salary', fmtMoney(r['salary'], cur)),
        kv('Penalty Deduction', '- ${fmtMoney(r['penaltyAmount'], cur)}'),
        kv('Overtime Addition', '+ ${fmtMoney(r['overtimeAmount'], cur)}'),
        kv('Net Payable', fmtMoney(r['netPayable'], cur)),
      ],
    ],
  );
}

Widget calendarGrid(BuildContext context, Map e, String ym) {
  final p = ym.split('-').map(int.parse).toList();
  final first = DateTime(p[0], p[1], 1);
  final days = DateTime(p[0], p[1] + 1, 0).day;
  final lead = first.weekday % 7;
  return Column(
    children: [
      Row(
        children: [
          for (final d in ['Su', 'Mo', 'Tu', 'We', 'Th', 'Fr', 'Sa'])
            Expanded(
              child: Text(
                d,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: muted,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
        ],
      ),
      const SizedBox(height: 8),
      GridView.builder(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 7,
          crossAxisSpacing: 6,
          mainAxisSpacing: 6,
        ),
        itemCount: lead + days,
        itemBuilder: (_, i) {
          if (i < lead) return const SizedBox.shrink();
          final day = i - lead + 1;
          final ds = '${p[0]}-${pad(p[1])}-${pad(day)}';
          final rec = store.attOf(e['id'], ds);
          final c = calcDay(
            store.settings,
            e,
            ds,
            rec,
            DateTime.now().millisecondsSinceEpoch,
          );
          final (bgc, fg) = switch (c.status) {
            'done' || 'present' || 'break' => (
                const Color(0xFFE3F4EA),
                const Color(0xFF14663D)
              ),
            'absent' => (const Color(0xFFFDECEC), const Color(0xFF9B1C1C)),
            'off' => (const Color(0xFFEDF2F7), muted),
            _ => (const Color(0xFFF5F9FB), navy),
          };
          return InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: () => dayDetailSheet(context, e, ds),
            child: Container(
              decoration: BoxDecoration(
                color: bgc,
                borderRadius: BorderRadius.circular(14),
              ),
              alignment: Alignment.center,
              child: Text(
                '$day',
                style: TextStyle(color: fg, fontWeight: FontWeight.w800),
              ),
            ),
          );
        },
      ),
    ],
  );
}

void dayDetailSheet(BuildContext context, Map e, String ds) {
  final rec = store.attOf(e['id'], ds);
  final c = calcDay(
    store.settings,
    e,
    ds,
    rec,
    DateTime.now().millisecondsSinceEpoch,
  );
  final d = parseDate(ds);
  final label = '${[
    'Monday',
    'Tuesday',
    'Wednesday',
    'Thursday',
    'Friday',
    'Saturday',
    'Sunday'
  ][d.weekday - 1]}, ${d.day} ${[
    'January',
    'February',
    'March',
    'April',
    'May',
    'June',
    'July',
    'August',
    'September',
    'October',
    'November',
    'December'
  ][d.month - 1]} ${d.year}';
  showModalBottomSheet(
    context: context,
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
    ),
    builder: (ctx) => Padding(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 30),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              label,
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800),
            ),
            Text(
              '${e['name']}  ${c.status}',
              style: const TextStyle(color: muted),
            ),
            const SizedBox(height: 10),
            kv('Gate In', fmtTime(rec?['in'] as int?)),
            kv(
              'Gate Out',
              '${fmtTime(rec?['out'] as int?)}${rec?['autoOut'] == true ? ' (automatic)' : ''}',
            ),
            kv(
              'Total Break',
              '${fmtDur(c.breakMins)} of ${fmtDur(c.breakAllowance)}',
            ),
            kv(
              'Worked',
              '${fmtDur(c.workedMins)} of ${fmtDur(c.requiredMins)}',
            ),
            kv('Late', c.lateMins > 0 ? fmtDur(c.lateMins) : '-'),
            kv('Penalty', c.penaltyMins > 0 ? fmtDur(c.penaltyMins) : '-'),
            kv('Expected Gate Out', fmtTime(c.expectedOut)),
            if (c.earlyMins > 0)
              kv('Early Arrival', '${fmtDur(c.earlyMins)} early'),
            if (c.earlyOut) kv('Gate Out', 'Early'),
            const SizedBox(height: 16),
            bigButton('Download Day Report (PDF)', () {
              Navigator.pop(ctx);
              exportDayPdf(context, e, ds);
            }, icon: Icons.description_outlined),
            const SizedBox(height: 10),
            ghostButton('Download Month Report (PDF)', () {
              Navigator.pop(ctx);
              exportEmployeePdf(context, e, ds.substring(0, 7));
            }, icon: Icons.description_outlined),
            if (store.isAdmin && rec != null) ...[
              const SizedBox(height: 10),
              FilledButton.icon(
                onPressed: () async {
                  Navigator.pop(ctx);
                  final ok = await confirmDialog(
                    context,
                    'Delete this day record?',
                    '${e['name']} attendance for $ds will be permanently deleted. This cannot be undone.',
                    'Delete Record',
                  );
                  if (!ok) return;
                  (store.db['attendance'] as Map)[e['id']]?.remove(ds);
                  (store.db['deletedDays'] as Map)['${e['id']}|$ds'] =
                      DateTime.now().millisecondsSinceEpoch;
                  store.save();
                  store.pushNow();
                  if (context.mounted) toast(context, 'Day record deleted');
                },
                icon: const Icon(Icons.delete_outline),
                label: const Text(
                  'Delete This Day Record',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFC22E2E),
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );
}

Widget correctionCard(BuildContext context, Map e) {
  final dateCtrl = TextEditingController(text: todayStr());
  final inCtrl = TextEditingController();
  final outCtrl = TextEditingController();
  final breakCtrl = TextEditingController(text: '60');
  return card(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        sectionTitle(
          Icons.edit_calendar_outlined,
          teal,
          'Correct Attendance',
          'Fix a date for this employee',
        ),
        TextField(
          controller: dateCtrl,
          decoration: fieldDeco('Date (YYYY-MM-DD)', Icons.calendar_today),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: inCtrl,
                readOnly: true,
                onTap: () async {
                  final t = await showTimePicker(
                      context: context, initialTime: TimeOfDay.now());
                  if (t != null) {
                    inCtrl.text =
                        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
                  }
                },
                decoration: fieldDeco('Gate In (HH:MM)', Icons.login),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: outCtrl,
                readOnly: true,
                onTap: () async {
                  final t = await showTimePicker(
                      context: context, initialTime: TimeOfDay.now());
                  if (t != null) {
                    outCtrl.text =
                        '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
                  }
                },
                decoration: fieldDeco('Gate Out (HH:MM)', Icons.logout),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        TextField(
          controller: breakCtrl,
          keyboardType: TextInputType.number,
          decoration: fieldDeco('Break minutes', Icons.coffee_outlined),
        ),
        const SizedBox(height: 16),
        bigButton('Save Correction', () {
          final ds = dateCtrl.text.trim();
          int? toTs(String v) {
            final p = v.trim().split(':');
            if (p.length != 2) return null;
            final d = parseDate(ds);
            return DateTime(
              d.year,
              d.month,
              d.day,
              int.parse(p[0]),
              int.parse(p[1]),
            ).millisecondsSinceEpoch;
          }

          final inTs = toTs(inCtrl.text);
          final outTs = outCtrl.text.trim().isEmpty ? null : toTs(outCtrl.text);
          if (inTs == null) {
            toast(context, 'Gate In time is required');
            return;
          }
          if (outTs != null && outTs <= inTs) {
            toast(context, 'Gate Out must be after Gate In');
            return;
          }
          final bm = int.tryParse(breakCtrl.text) ?? 0;
          store.setAtt(e['id'], ds, {
            'in': inTs,
            'out': outTs,
            'breaks': bm > 0
                ? [
                    {
                      's': inTs + 2 * 3600000,
                      'e': inTs + 2 * 3600000 + bm * 60000,
                    },
                  ]
                : [],
            'editedByAdmin': true,
          });
          store.pushNow();
          toast(context, 'Attendance corrected');
        }),
        const SizedBox(height: 10),
        FilledButton(
          onPressed: () async {
            final ds = dateCtrl.text.trim();
            final ok = await confirmDialog(
              context,
              'Delete attendance?',
              'The attendance record for $ds will be deleted.',
              'Delete',
            );
            if (!ok) return;
            store.setAtt(e['id'], ds, null);
            (store.db['deletedDays'] as Map)['${e['id']}|$ds'] =
                DateTime.now().millisecondsSinceEpoch;
            store.save();
            store.pushNow();
            if (context.mounted) toast(context, 'Attendance record deleted');
          },
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFFC22E2E),
            padding: const EdgeInsets.symmetric(vertical: 15),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(16),
            ),
          ),
          child: const Text(
            'Delete This Date Attendance',
            style: TextStyle(fontWeight: FontWeight.w800),
          ),
        ),
      ],
    ),
  );
}

class AdminReports extends StatefulWidget {
  const AdminReports({super.key});
  @override
  State<AdminReports> createState() => _AdminReportsState();
}

class _AdminReportsState extends State<AdminReports> {
  String ym = todayStr().substring(0, 7);
  void shift(int by) {
    final p = ym.split('-').map(int.parse).toList();
    final d = DateTime(p[0], p[1] + by);
    setState(() => ym = '${d.year}-${pad(d.month)}');
  }

  @override
  Widget build(BuildContext context) {
    final list =
        store.visibleEmployees().where((e) => e['role'] != 'admin').toList();
    final cur = store.settings['currency'];
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        const Text(
          'Reports',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            color: navy,
          ),
        ),
        const Text(
          'Month-end management, ready automatically',
          style: TextStyle(color: muted),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            IconButton(
              onPressed: () => shift(-1),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                monthLabel(ym),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            IconButton(
              onPressed: () => shift(1),
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 10),
        card(
          child: Column(
            children: [
              for (final e in list)
                Builder(
                  builder: (_) {
                    final r = monthReport(
                      store,
                      e,
                      ym,
                      DateTime.now().millisecondsSinceEpoch,
                    );
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      leading: avatar(e['name']),
                      title: Text(
                        e['name'],
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      subtitle: Text(
                        'Present ${r['present']}  Absent ${r['absent']}  Late ${r['lateDays']}  Penalty ${fmtDur(r['penaltyMins'])}',
                      ),
                      trailing: Text(
                        (r['salary'] as num) > 0
                            ? fmtMoney(r['netPayable'], cur)
                            : '-',
                        style: const TextStyle(fontWeight: FontWeight.w800),
                      ),
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute(
                          builder: (_) => EmployeeDetail(id: e['id']),
                        ),
                      ),
                    );
                  },
                ),
              if (list.isEmpty)
                const Padding(
                  padding: EdgeInsets.all(18),
                  child: Text(
                    'No employees yet',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                ),
            ],
          ),
        ),
        bigButton(
          'Download PDF Report',
          () => exportMonthlyPdf(context, ym),
          icon: Icons.description_outlined,
        ),
      ],
    );
  }
}

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});
  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  late final company = TextEditingController(
    text: store.settings['company'] ?? '',
  );
  late final shift = TextEditingController(
    text: '${store.settings['shiftHours'] ?? 8}',
  );
  late final breakMins = TextEditingController(
    text: '${store.settings['breakMins'] ?? 60}',
  );
  late final startTime = TextEditingController(
    text: store.settings['startTime'] ?? '10:00',
  );
  late final grace = TextEditingController(
    text: '${store.settings['graceMins'] ?? 10}',
  );
  late final absence = TextEditingController(
    text: '${store.settings['absencePenalty'] ?? 1000}',
  );
  late final lateRate = TextEditingController(
    text: '${store.settings['latePenaltyPerMin'] ?? 0}',
  );
  late final radius = TextEditingController(
    text: '${store.settings['officeRadius'] ?? 200}',
  );
  late final projectId = TextEditingController(
    text: (store.db['cloud'] as Map)['projectId'] ?? '',
  );
  late final apiKey = TextEditingController(
    text: (store.db['cloud'] as Map)['apiKey'] ?? '',
  );
  late final companyCode = TextEditingController(
    text: (store.db['cloud'] as Map)['companyCode'] ?? '',
  );
  late final cloudEmail = TextEditingController(
    text: store.db['owner']?['email'] ?? '',
  );
  final cloudPass = TextEditingController();
  final newPass = TextEditingController();
  final newPass2 = TextEditingController();
  bool busy = false;

  void saveRules() {
    final s = store.db['settings'] as Map;
    s['company'] =
        company.text.trim().isEmpty ? s['company'] : company.text.trim();
    s['shiftHours'] = num.tryParse(shift.text) ?? 8;
    s['breakMins'] = num.tryParse(breakMins.text) ?? 60;
    s['startTime'] = startTime.text.trim();
    s['graceMins'] = num.tryParse(grace.text) ?? 10;
    s['absencePenalty'] = num.tryParse(absence.text) ?? 1000;
    s['latePenaltyPerMin'] = num.tryParse(lateRate.text) ?? 0;
    s['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
    store.save();
    store.pushNow();
    toast(context, 'Settings saved');
    setState(() {});
  }

  Future<void> saveCloud() async {
    setState(() => busy = true);
    store.db['cloud'] = {
      'enabled': true,
      'projectId': projectId.text.trim().toLowerCase(),
      'apiKey': apiKey.text.trim(),
      'companyCode': companyCode.text.trim().replaceAll(' ', '-'),
    };
    store.save(skipSync: true);
    try {
      try {
        await store.authSignIn(
          cloudEmail.text.trim().toLowerCase(),
          cloudPass.text,
        );
      } catch (e) {
        if (e.toString().contains('INVALID_LOGIN_CREDENTIALS') ||
            e.toString().contains('EMAIL_NOT_FOUND')) {
          await store.authSignUp(
            cloudEmail.text.trim().toLowerCase(),
            cloudPass.text,
          );
        } else {
          rethrow;
        }
      }
      final owner = store.db['owner'] as Map?;
      if (owner != null) {
        owner['email'] = cloudEmail.text.trim().toLowerCase();
        owner['authUid'] = store.auth?['uid'];
        owner['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
      }
      store.save();
      final ok = await store.cloudPush();
      store.startAutoSync();
      if (mounted) {
        toast(context, ok ? 'Cloud connected' : 'Cloud could not connect');
      }
    } catch (e) {
      if (mounted) toast(context, authErrorText(e.toString()));
    }
    if (mounted) setState(() => busy = false);
  }

  String setupCode() {
    final c = store.db['cloud'] as Map;
    return base64Encode(
      utf8.encode(
        jsonEncode({
          'p': c['projectId'],
          'k': c['apiKey'],
          'c': c['companyCode'],
        }),
      ),
    );
  }

  Future<void> setOffice() async {
    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      if (mounted) {
        toast(context, 'Please allow location permission and turn on GPS');
      }
      return;
    }
    try {
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
        ),
      );
      final s = store.db['settings'] as Map;
      s['officeLat'] = pos.latitude;
      s['officeLng'] = pos.longitude;
      s['officeRadius'] = max(50, num.tryParse(radius.text) ?? 200);
      s['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
      store.save();
      store.pushNow();
      if (mounted) {
        toast(context, 'Office location saved');
        setState(() {});
      }
    } catch (_) {
      if (mounted) {
        toast(context, 'Please allow location permission and turn on GPS');
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = store.settings;
    final suspended = store.db['meta']?['suspended'] == true;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        const Text(
          'Settings',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            color: navy,
          ),
        ),
        const SizedBox(height: 16),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              sectionTitle(
                Icons.business_outlined,
                teal,
                'Company',
                'Name and attendance rules',
              ),
              fieldLabel('Company name'),
              TextField(
                controller: company,
                decoration: fieldDeco('Company name', Icons.business_outlined),
              ),
              const SizedBox(height: 14),
              Row(children: [
                Expanded(child: fieldLabel('Shift hours')),
                const SizedBox(width: 12),
                Expanded(child: fieldLabel('Break minutes')),
              ]),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: shift,
                      keyboardType: TextInputType.number,
                      decoration: fieldDeco('Shift hours', Icons.schedule),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: breakMins,
                      keyboardType: TextInputType.number,
                      decoration: fieldDeco(
                        'Break minutes',
                        Icons.coffee_outlined,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(children: [
                Expanded(child: fieldLabel('Shift start time')),
                const SizedBox(width: 12),
                Expanded(child: fieldLabel('Grace minutes')),
              ]),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: startTime,
                      decoration: fieldDeco('Start time', Icons.login_outlined),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: grace,
                      keyboardType: TextInputType.number,
                      decoration: fieldDeco(
                        'Grace minutes',
                        Icons.timer_outlined,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Row(children: [
                Expanded(child: fieldLabel('Absence penalty / day')),
                const SizedBox(width: 12),
                Expanded(child: fieldLabel('Late penalty / minute')),
              ]),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: absence,
                      keyboardType: TextInputType.number,
                      decoration: fieldDeco(
                        'Absence penalty / day',
                        Icons.money_off_outlined,
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      controller: lateRate,
                      keyboardType: TextInputType.number,
                      decoration: fieldDeco(
                        'Late penalty / minute',
                        Icons.warning_amber_outlined,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                'Absence penalty is deducted automatically for every absent day. Late penalty: leave 0 for now and decide later.',
                style: TextStyle(color: muted, fontSize: 13),
              ),
              const SizedBox(height: 16),
              bigButton('Save Settings', saveRules),
            ],
          ),
        ),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              sectionTitle(
                Icons.cloud_outlined,
                navy2,
                'Cloud Sync',
                'Firebase connection for all phones',
              ),
              kv('Status', store.cloudReady ? 'Connected' : 'Not connected'),
              TextField(
                controller: projectId,
                autocorrect: false,
                decoration: fieldDeco(
                  'Firebase Project ID',
                  Icons.cloud_outlined,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: apiKey,
                autocorrect: false,
                decoration: fieldDeco('Firebase API Key', Icons.key_outlined),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: companyCode,
                autocorrect: false,
                decoration: fieldDeco(
                  'Company Code (private)',
                  Icons.lock_outline,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: cloudEmail,
                keyboardType: TextInputType.emailAddress,
                decoration: fieldDeco('Your Email', Icons.mail_outline),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: cloudPass,
                obscureText: true,
                decoration: fieldDeco(
                  'Your Account Password',
                  Icons.key_outlined,
                ),
              ),
              const SizedBox(height: 16),
              bigButton(
                busy ? 'Connecting' : 'Save and Sync Now',
                busy ? null : saveCloud,
              ),
              if (store.cloudReady) ...[
                const SizedBox(height: 12),
                ghostButton('Show Setup Code for Employees', () {
                  showDialog(
                    context: context,
                    builder: (_) => AlertDialog(
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(26),
                      ),
                      title: const Text(
                        'Company Setup Code',
                        style: TextStyle(fontWeight: FontWeight.w800),
                      ),
                      content: SelectableText(setupCode()),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Close'),
                        ),
                      ],
                    ),
                  );
                }, icon: Icons.people_outline),
              ],
            ],
          ),
        ),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              sectionTitle(
                Icons.place_outlined,
                teal,
                'Office Location',
                'Attendance only inside the office',
              ),
              kv(
                'Status',
                s['officeLat'] != null
                    ? 'Set, attendance locked to office'
                    : 'Not set, attendance from anywhere',
              ),
              TextField(
                controller: radius,
                keyboardType: TextInputType.number,
                decoration: fieldDeco(
                  'Allowed distance (metres)',
                  Icons.place_outlined,
                ),
              ),
              const SizedBox(height: 14),
              ghostButton(
                'Set Office Location (stand in the office)',
                setOffice,
                icon: Icons.place_outlined,
              ),
              if (s['officeLat'] != null) ...[
                const SizedBox(height: 10),
                ghostButton('Remove Office Location', () {
                  final st = store.db['settings'] as Map;
                  st['officeLat'] = null;
                  st['officeLng'] = null;
                  st['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
                  store.save();
                  store.pushNow();
                  setState(() {});
                  toast(context, 'Office location removed');
                }),
              ],
              const SizedBox(height: 10),
              const Text(
                'Stand inside the office and tap Set Office Location. After that, Gate In and Gate Out will only work within the allowed distance.',
                style: TextStyle(color: muted, fontSize: 13),
              ),
            ],
          ),
        ),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              sectionTitle(
                Icons.shield_outlined,
                const Color(0xFF178A52),
                'Security',
                'Your administrator password',
              ),
              TextField(
                controller: newPass,
                obscureText: true,
                decoration: fieldDeco('New password', Icons.key_outlined),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: newPass2,
                obscureText: true,
                decoration: fieldDeco(
                  'Confirm new password',
                  Icons.key_outlined,
                ),
              ),
              const SizedBox(height: 16),
              ghostButton('Change Password', () async {
                if (newPass.text.length < 6 || newPass.text != newPass2.text) {
                  toast(
                    context,
                    'Passwords must match and be at least 6 characters',
                  );
                  return;
                }
                final owner = store.db['owner'] as Map?;
                if (owner != null) {
                  owner['passHash'] = hashPin(newPass.text);
                  owner['updatedAt'] = DateTime.now().millisecondsSinceEpoch;
                }
                store.save();
                store.pushNow();
                if (store.auth != null) {
                  try {
                    final j = await store.authCall('update', {
                      'idToken': store.auth!['idToken'],
                      'password': newPass.text,
                      'returnSecureToken': true,
                    });
                    store.storeAuth(j, store.auth!['email']);
                    store.save(skipSync: true);
                  } catch (_) {}
                }
                if (context.mounted) toast(context, 'Password changed');
              }, icon: Icons.key_outlined),
            ],
          ),
        ),
        card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              sectionTitle(
                Icons.shield_outlined,
                const Color(0xFFC22E2E),
                'Owner Controls',
                'Only you control access to this company',
              ),
              kv('Company access', suspended ? 'Paused' : 'Active'),
              kv(
                'Employees',
                '${store.employees.where((e) => e['active'] == true).length} active / ${store.employees.length} total',
              ),
              const SizedBox(height: 10),
              if (suspended)
                bigButton('Resume Company Access', () {
                  (store.db['meta'] as Map)['suspended'] = false;
                  (store.db['meta'] as Map)['suspendedAt'] =
                      DateTime.now().millisecondsSinceEpoch;
                  store.save();
                  store.pushNow();
                  setState(() {});
                }, icon: Icons.check)
              else
                FilledButton.icon(
                  onPressed: () {
                    (store.db['meta'] as Map)['suspended'] = true;
                    (store.db['meta'] as Map)['suspendedAt'] =
                        DateTime.now().millisecondsSinceEpoch;
                    store.save();
                    store.pushNow();
                    setState(() {});
                  },
                  icon: const Icon(Icons.shield_outlined),
                  label: const Text(
                    'Pause Company Access',
                    style: TextStyle(fontWeight: FontWeight.w800),
                  ),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFD97706),
                    padding: const EdgeInsets.symmetric(vertical: 15),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: () async {
                  final ok = await confirmDialog(
                    context,
                    'Delete Company',
                    'This deletes the whole company: all employees, all attendance and the cloud data. This cannot be undone.',
                    'Delete Company',
                  );
                  if (!ok) return;
                  if (store.cloudReady && store.auth != null) {
                    try {
                      await store.httpJson('DELETE', store.cloudUrl);
                    } catch (_) {}
                  }
                  store.db = Store.defaultDb();
                  store.session = null;
                  store.auth = null;
                  store.save(skipSync: true);
                  if (context.mounted) toast(context, 'Company deleted');
                },
                icon: const Icon(Icons.delete_outline),
                label: const Text(
                  'Delete Company',
                  style: TextStyle(fontWeight: FontWeight.w800),
                ),
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFFC22E2E),
                  padding: const EdgeInsets.symmetric(vertical: 15),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class EmployeeShell extends StatefulWidget {
  const EmployeeShell({super.key});
  @override
  State<EmployeeShell> createState() => _EmployeeShellState();
}

class _EmployeeShellState extends State<EmployeeShell> {
  int index = 0;
  static const items = [
    (Icons.home_outlined, 'Today'),
    (Icons.calendar_month_outlined, 'Calendar'),
    (Icons.bar_chart_outlined, 'My Report'),
  ];

  @override
  Widget build(BuildContext context) {
    final e = store.empById(store.session?['empId'] ?? '');
    if (e == null) {
      return const Scaffold(body: Center(child: Text('Account not found')));
    }
    if (store.db['meta']?['suspended'] == true) {
      return Scaffold(
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.shield_outlined,
                  size: 54,
                  color: Color(0xFFC22E2E),
                ),
                const SizedBox(height: 16),
                const Text(
                  'Access Paused',
                  style: TextStyle(fontSize: 24, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                const Text(
                  'Access is paused by your company administrator. Please contact your administrator.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: muted),
                ),
                const SizedBox(height: 22),
                ghostButton('Sign Out', () {
                  store.session = null;
                  store.auth = null;
                  store.save(skipSync: true);
                }, icon: Icons.logout),
              ],
            ),
          ),
        ),
      );
    }
    final pages = [
      EmployeeHome(emp: e),
      EmployeeCalendar(emp: e),
      EmployeeReport(emp: e),
    ];
    return PopScope(
      canPop: index == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => index = 0);
      },
      child: Scaffold(
        appBar: topBar(context, e['name']),
        drawer: appDrawer(
          context,
          e['name'],
          e['username'] ?? '',
          'Employee',
          index,
          (i) => setState(() => index = i),
          items,
        ),
        body:
            AnimatedBuilder(animation: store, builder: (_, __) => pages[index]),
        bottomNavigationBar: bottomNav(
          index,
          (i) => setState(() => index = i),
          items,
        ),
      ),
    );
  }
}

Future<bool> checkOfficeLocation(BuildContext context) async {
  final s = store.settings;
  if (s['officeLat'] == null || s['officeLng'] == null) return true;
  var perm = await Geolocator.checkPermission();
  if (perm == LocationPermission.denied) {
    perm = await Geolocator.requestPermission();
  }
  if (perm == LocationPermission.denied ||
      perm == LocationPermission.deniedForever) {
    if (context.mounted) {
      toast(
        context,
        'Please allow location permission and turn on GPS. Attendance can only be marked at the office.',
      );
    }
    return false;
  }
  try {
    final pos = await Geolocator.getCurrentPosition(
      locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
    );
    final d = Geolocator.distanceBetween(
      pos.latitude,
      pos.longitude,
      s['officeLat'],
      s['officeLng'],
    );
    final radius = (s['officeRadius'] ?? 200) as num;
    if (d <= radius) return true;
    if (context.mounted) {
      toast(
        context,
        'You are ${d.round()} metres away from the office. Gate In and Gate Out are only allowed within $radius metres of the office.',
      );
    }
    return false;
  } catch (_) {
    if (context.mounted) {
      toast(
        context,
        'Please allow location permission and turn on GPS. Attendance can only be marked at the office.',
      );
    }
    return false;
  }
}

class EmployeeHome extends StatefulWidget {
  final Map emp;
  const EmployeeHome({super.key, required this.emp});
  @override
  State<EmployeeHome> createState() => _EmployeeHomeState();
}

class _EmployeeHomeState extends State<EmployeeHome> {
  Timer? timer;
  @override
  void initState() {
    super.initState();
    timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
      if (DateTime.now().second == 0) store.autoGateOutCheck();
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> gateIn() async {
    if (!gateOpenNow()) {
      toast(
        context,
        'Gate In is closed right now. Gate In and Gate Out are open from 9:00 AM to 9:00 PM only.',
      );
      return;
    }
    if (!await checkOfficeLocation(context)) return;
    store.setAtt(widget.emp['id'], todayStr(), {
      'in': DateTime.now().millisecondsSinceEpoch,
      'out': null,
      'breaks': [],
    });
    store.pushNow();
    if (mounted) {
      toast(
        context,
        'Gate In recorded at ${fmtTime(DateTime.now().millisecondsSinceEpoch)}',
      );
    }
  }

  Future<void> gateOut(Map rec, DayCalc c) async {
    if (!gateOpenNow()) {
      toast(
        context,
        'Gate Out is closed right now. Gate In and Gate Out are open from 9:00 AM to 9:00 PM only.',
      );
      return;
    }
    if (!await checkOfficeLocation(context)) return;
    if (!mounted) return;
    final warn = c.workedMins < c.requiredMins
        ? ' Your work is still ${fmtDur(c.requiredMins - c.workedMins)} short, leaving now adds this shortfall to your penalty.'
        : '';
    final ok = await confirmDialog(
      context,
      'Gate Out now?',
      'Your Gate Out time will be recorded as ${fmtTime(DateTime.now().millisecondsSinceEpoch)}.$warn',
      'Gate Out',
    );
    if (!ok) return;
    rec['out'] = DateTime.now().millisecondsSinceEpoch;
    store.setAtt(widget.emp['id'], todayStr(), Map<String, dynamic>.from(rec));
    store.pushNow();
    if (mounted) toast(context, 'Gate Out recorded at ${fmtTime(rec['out'])}');
  }

  @override
  Widget build(BuildContext context) {
    final e = store.empById(widget.emp['id']) ?? widget.emp;
    final ds = todayStr();
    final rec = store.attOf(e['id'], ds);
    final c = calcDay(
      store.settings,
      e,
      ds,
      rec,
      DateTime.now().millisecondsSinceEpoch,
    );
    final now = DateTime.now();
    var h = now.hour;
    final ap = h >= 12 ? 'PM' : 'AM';
    h = h % 12 == 0 ? 12 : h % 12;
    final firstBreak = (rec?['breaks'] as List?)?.isNotEmpty == true
        ? rec!['breaks'][0]['s'] as int?
        : null;
    final (statusText, statusColor) = rec == null || rec['in'] == null
        ? ('Not arrived yet', muted)
        : c.onBreak
            ? ('Currently on break', const Color(0xFFD97706))
            : rec['out'] != null
                ? ('Attendance completed', navy2)
                : ('Present at work', const Color(0xFF178A52));
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        dashHead(
          e['name'],
          '${[
            'Monday',
            'Tuesday',
            'Wednesday',
            'Thursday',
            'Friday',
            'Saturday',
            'Sunday'
          ][now.weekday - 1]}, ${now.day} ${[
            'January',
            'February',
            'March',
            'April',
            'May',
            'June',
            'July',
            'August',
            'September',
            'October',
            'November',
            'December'
          ][now.month - 1]} ${now.year}\n${store.settings['company']}${e['department'] != null && e['department'] != '' ? '  ${e['department']}' : ''}',
        ),
        Container(
          margin: const EdgeInsets.only(bottom: 18),
          padding: const EdgeInsets.fromLTRB(22, 4, 22, 22),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [navy, Color(0xFF0D3552), navy2]),
            borderRadius:
                const BorderRadius.vertical(bottom: Radius.circular(28)),
            boxShadow: const [
              BoxShadow(
                color: Color(0x400B2440),
                blurRadius: 40,
                offset: Offset(0, 20),
              ),
            ],
          ),
          child: Column(
            children: [
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(text: '$h:${pad(now.minute)}'),
                    TextSpan(
                      text: ':${pad(now.second)} $ap',
                      style: const TextStyle(
                        fontSize: 20,
                        color: Colors.white70,
                      ),
                    ),
                  ],
                ),
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 46,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -1.5,
                ),
              ),
              const SizedBox(height: 12),
              statusPill(statusText, statusColor),
              const SizedBox(height: 20),
              ClipRRect(
                borderRadius: BorderRadius.circular(99),
                child: LinearProgressIndicator(
                  value: c.requiredMins == 0
                      ? 0
                      : min(1, c.workedMins / c.requiredMins),
                  minHeight: 9,
                  backgroundColor: Colors.white24,
                  color: const Color(0xFF2DD4BF),
                ),
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    '${fmtDur(c.workedMins)} worked',
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    '${fmtDur(c.requiredMins)} required',
                    style: const TextStyle(
                      color: Colors.white70,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 20),
              Row(
                children: [
                  _tl(
                    fmtTime(rec?['in'] as int?),
                    'GATE IN',
                    rec?['in'] != null,
                  ),
                  _tl(fmtTime(firstBreak), 'BREAK', firstBreak != null),
                  _tl(
                    fmtTime(rec?['out'] as int?),
                    'GATE OUT',
                    rec?['out'] != null,
                  ),
                ],
              ),
              const SizedBox(height: 20),
              if (rec == null || rec['in'] == null) ...[
                bigButton('Gate In, I Have Arrived', gateIn, icon: Icons.check),
                const SizedBox(height: 12),
                const Text(
                  'Gate open 9:00 AM to 9:00 PM. Time is recorded automatically.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white70, fontSize: 12.5),
                ),
              ] else if (c.onBreak)
                SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    onPressed: () {
                      for (final b in rec['breaks'] as List) {
                        b['e'] ??= DateTime.now().millisecondsSinceEpoch;
                      }
                      store.setAtt(e['id'], ds, rec);
                      store.pushNow();
                      toast(context, 'Break ended, welcome back');
                    },
                    icon: const Icon(Icons.check),
                    label: const FittedBox(
                        child: Text(
                      'End Break, I Am Back',
                      style:
                          TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
                    )),
                    style: FilledButton.styleFrom(
                      backgroundColor: const Color(0xFFD97706),
                      padding: const EdgeInsets.symmetric(
                          vertical: 16, horizontal: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(16),
                      ),
                    ),
                  ),
                )
              else if (rec['out'] == null)
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () {
                          (rec['breaks'] as List).add({
                            's': DateTime.now().millisecondsSinceEpoch,
                            'e': null,
                          });
                          store.setAtt(e['id'], ds, rec);
                          store.pushNow();
                          toast(
                            context,
                            'Break started at ${fmtTime(DateTime.now().millisecondsSinceEpoch)}',
                          );
                        },
                        icon: const Icon(Icons.coffee_outlined),
                        label: const Text(
                          'Start Break',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFFD97706),
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () => gateOut(rec, c),
                        icon: const Icon(Icons.logout),
                        label: const Text(
                          'Gate Out',
                          style: TextStyle(fontWeight: FontWeight.w800),
                        ),
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: navy,
                          padding: const EdgeInsets.symmetric(vertical: 16),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                      ),
                    ),
                  ],
                )
              else
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white24,
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: const Text(
                    'Your attendance for today is complete. Thank you.',
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
            ],
          ),
        ),
        statGrid([
          (
            Icons.schedule,
            teal,
            fmtDur(c.workedMins),
            'WORKED OF ${fmtDur(c.requiredMins)}',
          ),
          (
            Icons.coffee_outlined,
            const Color(0xFFD97706),
            fmtDur(c.breakMins),
            'BREAK OF ${fmtDur(c.breakAllowance)}',
          ),
          (Icons.logout, navy2, fmtTime(c.expectedOut), 'EXPECTED GATE OUT'),
          (
            Icons.warning_amber_outlined,
            c.penaltyMins > 0
                ? const Color(0xFFC22E2E)
                : const Color(0xFF178A52),
            fmtDur(c.penaltyMins),
            'PENALTY TODAY',
          ),
        ]),
        const SizedBox(height: 18),
        if (c.lateMins > 0)
          Container(
            margin: const EdgeInsets.only(bottom: 14),
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFFFEF3C7),
              borderRadius: BorderRadius.circular(16),
            ),
            child: Text(
              'You arrived ${fmtDur(c.lateMins)} late today. This is included in the penalty.',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        Builder(
          builder: (_) {
            final r = monthReport(
              store,
              e,
              ds.substring(0, 7),
              DateTime.now().millisecondsSinceEpoch,
            );
            return card(
              child: Column(
                children: [
                  sectionTitle(
                    Icons.bar_chart_outlined,
                    navy,
                    'This Month',
                    monthLabel(ds.substring(0, 7)),
                  ),
                  kv(
                    'Days Present',
                    '${r['present']} of ${r['workingDays']} working days',
                  ),
                  kv('Days Absent', '${r['absent']}'),
                  kv(
                    'Late Days',
                    '${r['lateDays']} (${fmtDur(r['lateMins'])})',
                  ),
                  kv('Total Penalty Time', fmtDur(r['penaltyMins'])),
                  kv(
                    'Absence Penalty (${r['absent']} x ${fmtMoney(r['absencePenaltyEach'], store.settings['currency'])})',
                    '- ${fmtMoney(r['absentDeduction'], store.settings['currency'])}',
                  ),
                ],
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _tl(String time, String label, bool hit) {
    return Expanded(
      child: Column(
        children: [
          Container(
            width: 14,
            height: 14,
            decoration: BoxDecoration(
              color: hit ? const Color(0xFF2DD4BF) : Colors.white24,
              shape: BoxShape.circle,
              border: Border.all(
                color: hit ? tealLight : Colors.white38,
                width: 3,
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            time,
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w800,
            ),
          ),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 0.6,
            ),
          ),
        ],
      ),
    );
  }
}

class EmployeeCalendar extends StatefulWidget {
  final Map emp;
  const EmployeeCalendar({super.key, required this.emp});
  @override
  State<EmployeeCalendar> createState() => _EmployeeCalendarState();
}

class _EmployeeCalendarState extends State<EmployeeCalendar> {
  String ym = todayStr().substring(0, 7);
  void shift(int by) {
    final p = ym.split('-').map(int.parse).toList();
    final d = DateTime(p[0], p[1] + by);
    setState(() => ym = '${d.year}-${pad(d.month)}');
  }

  @override
  Widget build(BuildContext context) {
    final e = store.empById(widget.emp['id']) ?? widget.emp;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        const Text(
          'Calendar',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            color: navy,
          ),
        ),
        Text(
          '${e['name']}, tap any date for its full report',
          style: const TextStyle(color: muted),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            IconButton(
              onPressed: () => shift(-1),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                monthLabel(ym),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            IconButton(
              onPressed: () => shift(1),
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 10),
        card(child: calendarGrid(context, e, ym)),
      ],
    );
  }
}

class EmployeeReport extends StatefulWidget {
  final Map emp;
  const EmployeeReport({super.key, required this.emp});
  @override
  State<EmployeeReport> createState() => _EmployeeReportState();
}

class _EmployeeReportState extends State<EmployeeReport> {
  String ym = todayStr().substring(0, 7);
  void shift(int by) {
    final p = ym.split('-').map(int.parse).toList();
    final d = DateTime(p[0], p[1] + by);
    setState(() => ym = '${d.year}-${pad(d.month)}');
  }

  @override
  Widget build(BuildContext context) {
    final e = store.empById(widget.emp['id']) ?? widget.emp;
    final r = monthReport(store, e, ym, DateTime.now().millisecondsSinceEpoch);
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 30),
      children: [
        const Text(
          'My Report',
          style: TextStyle(
            fontSize: 24,
            fontWeight: FontWeight.w800,
            color: navy,
          ),
        ),
        Text(
          '${e['name']}  @${e['username'] ?? e['id']}',
          style: const TextStyle(color: muted),
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            IconButton(
              onPressed: () => shift(-1),
              icon: const Icon(Icons.chevron_left),
            ),
            Expanded(
              child: Text(
                monthLabel(ym),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            IconButton(
              onPressed: () => shift(1),
              icon: const Icon(Icons.chevron_right),
            ),
          ],
        ),
        const SizedBox(height: 10),
        card(child: reportTotals(r, store.settings['currency'])),
        bigButton(
          'Download Month Report (PDF)',
          () => exportEmployeePdf(context, e, ym),
          icon: Icons.description_outlined,
        ),
      ],
    );
  }
}

String pdfEscape(String s) =>
    s.replaceAll('\\', '\\\\').replaceAll('(', '\\(').replaceAll(')', '\\)');

Future<void> savePdf(
  BuildContext context,
  String filename,
  List<String> lines,
) async {
  final content = StringBuffer();
  content.writeln('BT /F1 20 Tf 48 790 Td (TapIn) Tj ET');
  content.writeln(
    'BT /F1 11 Tf 48 772 Td (${pdfEscape(store.settings['company'] ?? '')}) Tj ET',
  );
  var y = 736;
  for (final line in lines) {
    content.writeln('BT /F1 11 Tf 48 $y Td (${pdfEscape(line)}) Tj ET');
    y -= 20;
    if (y < 60) break;
  }
  content.writeln('BT /F1 9 Tf 48 36 Td (Made by Muhammad Saad Jadoon) Tj ET');
  final stream = content.toString();
  final objects = <String>[
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] /Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >>',
    '<< /Length ${stream.length} >>\nstream\n$stream\nendstream',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica-Bold >>',
  ];
  final out = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (var i = 0; i < objects.length; i++) {
    offsets.add(out.length);
    out.write('${i + 1} 0 obj\n${objects[i]}\nendobj\n');
  }
  final xref = out.length;
  out.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final o in offsets) {
    out.write('${o.toString().padLeft(10, '0')} 00000 n \n');
  }
  out.write(
    'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF',
  );
  final dir = Directory('/storage/emulated/0/Download');
  try {
    await dir.create(recursive: true);
    await File('${dir.path}/$filename').writeAsString(out.toString());
    if (context.mounted) toast(context, 'Saved to Downloads: $filename');
  } catch (_) {
    final fallback = Directory.systemTemp;
    await File('${fallback.path}/$filename').writeAsString(out.toString());
    if (context.mounted) toast(context, 'PDF saved: $filename');
  }
}

void exportDayPdf(BuildContext context, Map e, String ds) {
  final rec = store.attOf(e['id'], ds);
  final c = calcDay(
    store.settings,
    e,
    ds,
    rec,
    DateTime.now().millisecondsSinceEpoch,
  );
  savePdf(context, 'TapIn-${e['id']}-$ds.pdf', [
    'Day Report - ${e['name']}',
    'Date: $ds',
    'Gate In: ${fmtTime(rec?['in'] as int?)}',
    'Gate Out: ${fmtTime(rec?['out'] as int?)}',
    'Total Break: ${fmtDur(c.breakMins)} of ${fmtDur(c.breakAllowance)}',
    'Worked: ${fmtDur(c.workedMins)} of ${fmtDur(c.requiredMins)}',
    'Late: ${fmtDur(c.lateMins)}',
    'Penalty: ${fmtDur(c.penaltyMins)}',
    'Expected Gate Out: ${fmtTime(c.expectedOut)}',
  ]);
}

void exportEmployeePdf(BuildContext context, Map e, String ym) {
  final r = monthReport(store, e, ym, DateTime.now().millisecondsSinceEpoch);
  final cur = store.settings['currency'];
  savePdf(context, 'TapIn-${e['id']}-$ym.pdf', [
    'Monthly Report - ${e['name']}',
    monthLabel(ym),
    'Working Days: ${r['workingDays']}',
    'Present / Absent: ${r['present']} / ${r['absent']}',
    'Late Days: ${r['lateDays']} (${fmtDur(r['lateMins'])})',
    'Total Worked: ${fmtDur(r['workedMins'])} of ${fmtDur(r['requiredMins'])}',
    'Total Penalty Time: ${fmtDur(r['penaltyMins'])}',
    'Absence Penalty: - ${fmtMoney(r['absentDeduction'], cur)}',
    'Salary: ${fmtMoney(r['salary'], cur)}',
    'Penalty Deduction: - ${fmtMoney(r['penaltyAmount'], cur)}',
    'Overtime Addition: + ${fmtMoney(r['overtimeAmount'], cur)}',
    'Net Payable: ${fmtMoney(r['netPayable'], cur)}',
  ]);
}

void exportMonthlyPdf(BuildContext context, String ym) {
  final cur = store.settings['currency'];
  final lines = <String>['Monthly Report', monthLabel(ym), ''];
  for (final e in store.visibleEmployees().where((e) => e['role'] != 'admin')) {
    final r = monthReport(store, e, ym, DateTime.now().millisecondsSinceEpoch);
    lines.add(
      '${e['name']}  Present ${r['present']}  Absent ${r['absent']}  Late ${r['lateDays']}  Penalty ${fmtDur(r['penaltyMins'])}  Net ${(r['salary'] as num) > 0 ? fmtMoney(r['netPayable'], cur) : '-'}',
    );
  }
  savePdf(context, 'TapIn-Monthly-$ym.pdf', lines);
}
