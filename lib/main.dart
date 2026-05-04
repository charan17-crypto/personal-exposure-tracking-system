import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:geocoding/geocoding.dart';
import 'package:activity_recognition_flutter/activity_recognition_flutter.dart' as ar;

// ─── API Keys ────────────────────────────────────────────────────────────────
const String WAQI_KEY  = "4f736703204a2c7ad1fe70c36d3b3fe5ebdda6ec";
const String IQAIR_KEY = "f0a9c7a4-bfa0-450a-ae62-62d668993199";

// ─── IQAir base URL ──────────────────────────────────────────────────────────
const String IQAIR_BASE = "https://api.airvisual.com/v2";
const _bg     = Color(0xFF0A0E1A);
const _card   = Color(0xFF111827);
const _cyan   = Color(0xFF00E5FF);
const _green  = Color(0xFF69FF7D);
const _yellow = Color(0xFFFFE566);
const _orange = Color(0xFFFF9A3C);
const _red    = Color(0xFFFF5C5C);
const _purple = Color(0xFFBB6BD9);

final FlutterLocalNotificationsPlugin _notifPlugin =
    FlutterLocalNotificationsPlugin();

TextStyle _mono({
  double size = 14,
  FontWeight weight = FontWeight.w400,
  Color color = Colors.white,
}) =>
    TextStyle(fontFamily: 'RobotoMono', fontSize: size, fontWeight: weight, color: color);

TextStyle _sans({
  double size = 14,
  FontWeight weight = FontWeight.w400,
  Color color = Colors.white,
  double? height,
  double letterSpacing = 0,
}) =>
    TextStyle(fontFamily: 'Roboto', fontSize: size, fontWeight: weight, color: color, height: height, letterSpacing: letterSpacing);

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await requestLocationPermission();
  await Permission.activityRecognition.request();
  await Permission.notification.request();
  await _initNotifications();
  await initializeService();
  runApp(const MyApp());
}

Future<void> _initNotifications() async {
  const android = AndroidInitializationSettings('@mipmap/ic_launcher');
  const ios = DarwinInitializationSettings();
  await _notifPlugin.initialize(const InitializationSettings(android: android, iOS: ios));
  const channel = AndroidNotificationChannel(
    'airdose_alerts', 'AirDose Alerts',
    description: 'AQI alerts',
    importance: Importance.high,
  );
  await _notifPlugin
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
      ?.createNotificationChannel(channel);
}

Future<void> _sendNotification(int id, String title, String body) async {
  const androidDetails = AndroidNotificationDetails(
    'airdose_alerts', 'AirDose Alerts',
    channelDescription: 'AQI alerts',
    importance: Importance.high,
    priority: Priority.high,
    icon: '@mipmap/ic_launcher',
  );
  await _notifPlugin.show(
    id, title, body,
    const NotificationDetails(android: androidDetails, iOS: DarwinNotificationDetails()),
  );
}

Future<void> initializeService() async {
  final service = FlutterBackgroundService();
  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      isForegroundMode: true,
      autoStart: true,
      autoStartOnBoot: true,
      foregroundServiceNotificationId: 999,
    ),
    iosConfiguration: IosConfiguration(autoStart: true, onForeground: onStart),
  );
  await service.startService();
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  await _initNotifications();
  _startActivityTrackingBg();
  await _fetchAndStore();
  Timer.periodic(const Duration(seconds: 60), (_) async {
    await _fetchAndStore();
  });
}

// ─── Background fetch using WAQI (home screen GPS dose tracking) ─────────────
Future<void> _fetchAndStore() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final now   = DateTime.now();
    final today = _dateKey(now);

    if (prefs.getString("last_date") != today) {
      await prefs.setDouble("dose", 0);
      await prefs.setString("last_date", today);
      final h = _decodeHistory(prefs.getString("history"));
      h[today] = 0.0;
      await prefs.setString("history", jsonEncode(h));
    }

    final pos  = await Geolocator.getCurrentPosition(desiredAccuracy: LocationAccuracy.high);
    final data = await getAQIData(pos.latitude, pos.longitude); // WAQI
    if (data == null) return;

    await prefs.setString("iqair_city", data['city']?['name'] ?? '');

    final aqi  = _parseAQI(data['aqi']) ?? 0;
    final pm25 = aqiToPm25(aqi);

    final activity  = prefs.getString("activity")  ?? "Resting";
    final condition = prefs.getString("condition") ?? "Normal";
    final age       = prefs.getInt("age")          ?? 25;

    final vr  = getEffectiveVentilationRate(activity, condition, age);
    final dep = getDepositionFactor(condition);

    final dose        = pm25 * vr * dep * 1.0;
    final updatedDose = (prefs.getDouble("dose") ?? 0) + dose;

    await prefs.setDouble("dose", updatedDose);
    await prefs.setString("location", await getAddress(pos.latitude, pos.longitude));
    await prefs.setDouble("aqi",  aqi);
    await prefs.setDouble("pm25", pm25);

    final h = _decodeHistory(prefs.getString("history"));
    h[today] = updatedDose;
    await prefs.setString("history", jsonEncode(h));
    await prefs.setInt("last_updated", now.millisecondsSinceEpoch);

    await _checkAndNotify(aqi, prefs);
  } catch (e) {
    debugPrint("BG ERROR: $e");
  }
}

Future<void> _checkAndNotify(double aqi, SharedPreferences prefs) async {
  final today    = _dateKey(DateTime.now());
  final notifKey = "notif_$today";
  if (aqi > 100 && !(prefs.getBool(notifKey) ?? false)) {
    String title, body;
    if (aqi <= 150) {
      title = "😷 Air Quality Degraded";
      body  = "AQI is ${aqi.toStringAsFixed(0)} — Unhealthy for sensitive groups. Limit outdoor time.";
    } else if (aqi <= 200) {
      title = "⚠️ Unhealthy Air Quality";
      body  = "AQI is ${aqi.toStringAsFixed(0)} — Unhealthy for all. Avoid outdoor exertion.";
    } else if (aqi <= 300) {
      title = "🔴 Very Unhealthy Air";
      body  = "AQI is ${aqi.toStringAsFixed(0)} — Stay indoors. Use an air purifier if available.";
    } else {
      title = "☠️ Hazardous Air";
      body  = "AQI is ${aqi.toStringAsFixed(0)} — HAZARDOUS. Avoid all outdoor activity.";
    }
    await _sendNotification(1, title, body);
    await prefs.setBool(notifKey, true);
  }
}

void _startActivityTrackingBg() {
  try {
    ar.ActivityRecognition().activityStream().listen((event) async {
      try {
        String d = "Resting";
        if (event.type == ar.ActivityType.walking) d = "Walking";
        if (event.type == ar.ActivityType.running) d = "Running";
        final p = await SharedPreferences.getInstance();
        await p.setString("activity", d);
      } catch (_) {}
    }, onError: (_) {});
  } catch (_) {}
}

String _dateKey(DateTime dt) =>
    "${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}";

Map<String, dynamic> _decodeHistory(String? raw) {
  if (raw == null) return {};
  try { return jsonDecode(raw) as Map<String, dynamic>; } catch (_) { return {}; }
}

Future<void> requestLocationPermission() async {
  LocationPermission p = await Geolocator.checkPermission();
  if (p == LocationPermission.denied)        p = await Geolocator.requestPermission();
  if (p == LocationPermission.deniedForever) await Geolocator.openAppSettings();
  await Permission.location.request();
  await Permission.locationAlways.request();
}

double? _parseAQI(dynamic v) {
  if (v == null) return null;
  if (v is num)    return v.toDouble();
  if (v is String) {
    if (v == "-" || v.trim().isEmpty) return null;
    return double.tryParse(v);
  }
  return null;
}

double aqiToPm25(double aqi) {
  const List<List<double>> bp = [
    [0,   50,  0.0,   12.0],
    [51,  100, 12.1,  35.4],
    [101, 150, 35.5,  55.4],
    [151, 200, 55.5,  150.4],
    [201, 300, 150.5, 250.4],
    [301, 400, 250.5, 350.4],
    [401, 500, 350.5, 500.4],
  ];
  for (final b in bp) {
    if (aqi >= b[0] && aqi <= b[1]) {
      return (aqi - b[0]) / (b[1] - b[0]) * (b[3] - b[2]) + b[2];
    }
  }
  return aqi * 0.6;
}

double getVentilationRate(String activity) {
  switch (activity) {
    case "Running": return 0.06;
    case "Walking": return 0.02;
    default:        return 0.007;
  }
}

double getEffectiveVentilationRate(String activity, String condition, int age) {
  double base = getVentilationRate(activity);
  double ageFactor = 1.0;
  if (age < 12)      ageFactor = 1.35;
  else if (age > 65) ageFactor = 1.15;
  double conditionFactor = 1.0;
  switch (condition) {
    case "Mild":   conditionFactor = 1.30; break;
    case "Severe": conditionFactor = 1.65; break;
  }
  return base * ageFactor * conditionFactor;
}

double getDepositionFactor(String condition) {
  switch (condition) {
    case "Mild":   return 0.50;
    case "Severe": return 0.60;
    default:       return 0.40;
  }
}

// ─── WAQI — used for home screen GPS tracking only ───────────────────────────
Future<Map<String, dynamic>?> getAQIData(double lat, double lon) async {
  try {
    final res = await http.get(
      Uri.parse("https://api.waqi.info/feed/geo:$lat;$lon/?token=$WAQI_KEY"),
    );
    final d = jsonDecode(res.body);
    if (d["status"] == "ok") return d["data"];
  } catch (e) { debugPrint("WAQI API error: $e"); }
  return null;
}

// ═══════════════════════════════════════════════════════════════════════════════
// IQAir API — used for Area Checker & Exposure Calculator
// ═══════════════════════════════════════════════════════════════════════════════

/// Fetches list of supported countries from IQAir.
Future<List<String>> iqairGetCountries() async {
  try {
    final res = await http.get(Uri.parse(
      "$IQAIR_BASE/countries?key=$IQAIR_KEY",
    ));
    final d = jsonDecode(res.body);
    if (d["status"] == "success") {
      return List<String>.from((d["data"] as List).map((e) => e["country"]));
    }
  } catch (e) { debugPrint("IQAir countries error: $e"); }
  return [];
}

/// Fetches list of states in a country from IQAir.
Future<List<String>> iqairGetStates(String country) async {
  try {
    final res = await http.get(Uri.parse(
      "$IQAIR_BASE/states?country=${Uri.encodeComponent(country)}&key=$IQAIR_KEY",
    ));
    final d = jsonDecode(res.body);
    if (d["status"] == "success") {
      return List<String>.from((d["data"] as List).map((e) => e["state"]));
    }
  } catch (e) { debugPrint("IQAir states error: $e"); }
  return [];
}

/// Fetches list of cities in a state/country from IQAir.
Future<List<String>> iqairGetCities(String state, String country) async {
  try {
    final res = await http.get(Uri.parse(
      "$IQAIR_BASE/cities?state=${Uri.encodeComponent(state)}&country=${Uri.encodeComponent(country)}&key=$IQAIR_KEY",
    ));
    final d = jsonDecode(res.body);
    if (d["status"] == "success") {
      return List<String>.from((d["data"] as List).map((e) => e["city"]));
    }
  } catch (e) { debugPrint("IQAir cities error: $e"); }
  return [];
}

/// Fetches AQI data for a specific city via IQAir.
/// Returns a normalized map with keys: city, aqi, pm25, pm10, o3, no2, source
Future<Map<String, dynamic>?> iqairGetCityData(String city, String state, String country) async {
  try {
    final res = await http.get(Uri.parse(
      "$IQAIR_BASE/city?city=${Uri.encodeComponent(city)}"
      "&state=${Uri.encodeComponent(state)}"
      "&country=${Uri.encodeComponent(country)}"
      "&key=$IQAIR_KEY",
    ));
    final d = jsonDecode(res.body);
    if (d["status"] == "success") {
      return _normalizeIQAirCity(d["data"]);
    } else {
      debugPrint("IQAir city error: ${d['status']} ${d['data']}");
    }
  } catch (e) { debugPrint("IQAir city API error: $e"); }
  return null;
}

/// Fetches AQI for nearest station to a lat/lon via IQAir.
Future<Map<String, dynamic>?> iqairGetNearestStation(double lat, double lon) async {
  try {
    final res = await http.get(Uri.parse(
      "$IQAIR_BASE/nearest_city?lat=$lat&lon=$lon&key=$IQAIR_KEY",
    ));
    final d = jsonDecode(res.body);
    if (d["status"] == "success") {
      return _normalizeIQAirCity(d["data"]);
    }
  } catch (e) { debugPrint("IQAir nearest error: $e"); }
  return null;
}

/// Normalizes IQAir API response into a consistent map used by the UI.
Map<String, dynamic> _normalizeIQAirCity(Map<String, dynamic> data) {
  final pollution = data["current"]?["pollution"] ?? {};
  final weather   = data["current"]?["weather"]   ?? {};
  final aqiUs     = (pollution["aqius"] as num?)?.toDouble() ?? 0;
  final pm25      = aqiToPm25(aqiUs);

  return {
    "city":    data["city"]    ?? "",
    "state":   data["state"]   ?? "",
    "country": data["country"] ?? "",
    "aqi":     aqiUs,
    "pm25":    pm25,
    "pm10":    0.0,   // IQAir free tier does not provide pm10/o3/no2 directly
    "o3":      0.0,
    "no2":     0.0,
    "temp":    (weather["tp"] as num?)?.toDouble(),
    "humidity":(weather["hu"] as num?)?.toDouble(),
    "source":  "IQAir",
  };
}

/// Smart search: geocodes the keyword, then hits IQAir nearest station.
/// Falls back to geocode → nearest if direct city lookup fails.
Future<Map<String, dynamic>?> iqairSearchByKeyword(String keyword) async {
  try {
    // Step 1: geocode the keyword to lat/lon
    final locations = await locationFromAddress(keyword);
    if (locations.isNotEmpty) {
      final loc  = locations[0];
      final data = await iqairGetNearestStation(loc.latitude, loc.longitude);
      if (data != null) return data;
    }
  } catch (e) { 
    debugPrint("IQAir geocode search error: $e");
  }
  return null;
}

Future<String> getAddress(double lat, double lon) async {
  try {
    final p = await placemarkFromCoordinates(lat, lon);
    if (p.isEmpty) return "Unknown location";
    final place    = p[0];
    final area     = place.subLocality ?? "";
    final locality = place.locality ?? "";
    final admin    = place.administrativeArea ?? "";
    if (area.isNotEmpty)     return "$area, $locality";
    if (locality.isNotEmpty) return "$locality, $admin";
    return admin.isNotEmpty ? admin : "Unknown location";
  } catch (_) { return "Location unavailable"; }
}

// ═══════════════════════════════════════════════════════════════════════════════
// APP
// ═══════════════════════════════════════════════════════════════════════════════
class MyApp extends StatelessWidget {
  const MyApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    themeMode: ThemeMode.dark,
    darkTheme: ThemeData.dark().copyWith(
      scaffoldBackgroundColor: _bg,
      colorScheme: const ColorScheme.dark(primary: _cyan, secondary: _green, surface: _card),
      cardColor: _card,
      appBarTheme: const AppBarTheme(backgroundColor: _bg, elevation: 0),
    ),
    debugShowCheckedModeBanner: false,
    home: const HomeScreen(),
  );
}

// ═══════════════════════════════════════════════════════════════════════════════
// HOME SCREEN — unchanged, still uses WAQI for GPS dose tracking
// ═══════════════════════════════════════════════════════════════════════════════
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  double aqi = 0, dose = 0, pm25 = 0;
  String location = "Fetching location…", activity = "Resting",
         condition = "Normal", iqAirCity = "";
  int    _lastUpdated = 0;
  Timer? _timer;
  late AnimationController _pulseCtrl;
  late Animation<double>   _pulseAnim;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startActivityTracking();
    _pulseCtrl = AnimationController(vsync: this, duration: const Duration(seconds: 2))
      ..repeat(reverse: true);
    _pulseAnim = Tween(begin: 0.95, end: 1.05)
        .animate(CurvedAnimation(parent: _pulseCtrl, curve: Curves.easeInOut));
    _loadData();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _loadData());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _loadData();
  }

  void _startActivityTracking() {
    try {
      ar.ActivityRecognition().activityStream().listen((event) async {
        String d = "Resting";
        if (event.type == ar.ActivityType.walking) d = "Walking";
        if (event.type == ar.ActivityType.running) d = "Running";
        final p = await SharedPreferences.getInstance();
        await p.setString("activity", d);
        if (mounted) setState(() => activity = d);
      }, onError: (_) {});
    } catch (_) {}
  }

  Future<void> _loadData() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    if (!mounted) return;
    final lastDate = p.getString("last_date") ?? "";
    final today    = _dateKey(DateTime.now());
    setState(() {
      aqi          = p.getDouble("aqi")   ?? 0;
      dose         = lastDate == today ? (p.getDouble("dose") ?? 0) : 0;
      pm25         = p.getDouble("pm25")  ?? 0;
      location     = p.getString("location")  ?? "Waiting for GPS…";
      activity     = p.getString("activity")  ?? "Resting";
      condition    = p.getString("condition") ?? "Normal";
      iqAirCity    = p.getString("iqair_city") ?? "";
      _lastUpdated = p.getInt("last_updated")  ?? 0;
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _timer?.cancel();
    _pulseCtrl.dispose();
    super.dispose();
  }

  Color  _aqiColor(double v) {
    if (v <= 50)  return _green;
    if (v <= 100) return _yellow;
    if (v <= 150) return _orange;
    if (v <= 200) return _red;
    if (v <= 300) return _purple;
    return _red;
  }

  String _aqiLabel(double v) {
    if (v <= 50)  return "Good";
    if (v <= 100) return "Moderate";
    if (v <= 150) return "Sensitive";
    if (v <= 200) return "Unhealthy";
    if (v <= 300) return "Very Unhealthy";
    return "Hazardous";
  }

  String _advice(double aqi, String cond) {
    if (aqi <= 50)  return "Perfect for outdoor activities.";
    if (aqi <= 100) return cond != "Normal"
        ? "Limit prolonged outdoor time." : "Acceptable quality.";
    if (aqi <= 150) return cond == "Severe"
        ? "Stay indoors. Wear N95 mask." : "Reduce outdoor exertion.";
    if (aqi <= 200) return "Avoid running outdoors. Mask recommended.";
    if (aqi <= 300) return "Stay indoors as much as possible.";
    return "HAZARDOUS — Stay indoors. Use air purifier.";
  }

  String _lastUpdatedText() {
    if (_lastUpdated == 0) return "Never updated";
    final diff = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch(_lastUpdated));
    if (diff.inSeconds < 90)  return "Updated just now";
    if (diff.inMinutes < 60)  return "Updated ${diff.inMinutes}m ago";
    return "Updated ${diff.inHours}h ago";
  }

  IconData _actIcon(String a) {
    if (a == "Running") return Icons.directions_run_rounded;
    if (a == "Walking") return Icons.directions_walk_rounded;
    return Icons.airline_seat_recline_normal_rounded;
  }

  void _push(Widget w) =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => w));

  @override
  Widget build(BuildContext context) {
    final color = _aqiColor(aqi);
    final label = _aqiLabel(aqi);
    return Scaffold(
      body: CustomScrollView(slivers: [
        SliverAppBar(
          floating: true, pinned: true, backgroundColor: _bg,
          title: Row(children: [
            const Icon(Icons.air_rounded, color: _cyan, size: 20),
            const SizedBox(width: 8),
            Text("AirDose", style: _mono(size: 18, weight: FontWeight.w700, color: _cyan)),
          ]),
          actions: [
            _navBtn(Icons.search_rounded,         () => _push(const AreaCheckerScreen())),
            _navBtn(Icons.calculate_outlined,     () => _push(const ExposureCalculatorScreen())),
            _navBtn(Icons.person_outline_rounded, () => _push(const ProfileScreen())),
            _navBtn(Icons.bar_chart_rounded,      () => _push(const HistoryScreen())),
            _navBtn(Icons.info_outline_rounded,   () => _push(const AboutScreen())),
            const SizedBox(width: 4),
          ],
        ),
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.location_on_rounded, color: _cyan, size: 14),
                const SizedBox(width: 4),
                Expanded(child: Text(location, style: _sans(size: 12, color: Colors.white60))),
                if (activity != "Resting") _pill(_actIcon(activity), activity, _cyan),
              ]),
              const SizedBox(height: 4),
              Text(_lastUpdatedText(), style: _sans(size: 10, color: Colors.white30)),
              if (iqAirCity.isNotEmpty) ...[
                const SizedBox(height: 2),
                Row(children: [
                  const Icon(Icons.info_outline_rounded, size: 10, color: Colors.white24),
                  const SizedBox(width: 4),
                  Text("AQI station: $iqAirCity", style: _sans(size: 10, color: Colors.white24)),
                ]),
              ],
              if (condition != "Normal") ...[
                const SizedBox(height: 6),
                Row(children: [
                  Icon(Icons.medical_services_outlined, size: 11,
                      color: condition == "Severe" ? _red : _orange),
                  const SizedBox(width: 4),
                  Text("$condition respiratory condition — dose adjusted",
                      style: _sans(size: 10,
                          color: condition == "Severe" ? _red : _orange)),
                ]),
              ],
              const SizedBox(height: 24),
              Center(
                child: AnimatedBuilder(
                  animation: _pulseAnim,
                  builder: (_, __) => Transform.scale(
                    scale: _pulseAnim.value,
                    child: Container(
                      width: 200, height: 200,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle, color: _card,
                        border: Border.all(color: color, width: 3),
                        boxShadow: [BoxShadow(
                          color: color.withValues(alpha: 0.35),
                          blurRadius: 40, spreadRadius: 8,
                        )],
                      ),
                      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Text(aqi.toStringAsFixed(0),
                            style: _mono(size: 56, weight: FontWeight.w900, color: color)),
                        Text("AQI",
                            style: _sans(size: 12, color: Colors.white38, letterSpacing: 4)),
                        const SizedBox(height: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
                          decoration: BoxDecoration(
                            color: color.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(20),
                          ),
                          child: Text(label,
                              style: _sans(size: 12, weight: FontWeight.w600, color: color)),
                        ),
                      ]),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 24),
              Row(children: [
                Expanded(child: _statCard("PM2.5", "${pm25.toStringAsFixed(1)} µg/m³",
                    Icons.grain_rounded, _yellow)),
                const SizedBox(width: 12),
                Expanded(child: _statCard("Condition", condition,
                    Icons.favorite_outline_rounded, _red)),
              ]),
              const SizedBox(height: 12),
              _doseCard(dose),
              const SizedBox(height: 12),
              _adviceCard(_advice(aqi, condition), color),
              const SizedBox(height: 16),
              Row(children: [
                Expanded(child: _quickBtn(Icons.search_rounded, "Check Area AQI", _cyan,
                    () => _push(const AreaCheckerScreen()))),
                const SizedBox(width: 12),
                Expanded(child: _quickBtn(Icons.calculate_outlined, "Exposure Calc", _purple,
                    () => _push(const ExposureCalculatorScreen()))),
              ]),
            ]),
          ),
        ),
      ]),
    );
  }

  Widget _navBtn(IconData icon, VoidCallback onTap) =>
      IconButton(icon: Icon(icon, size: 20, color: Colors.white70), onPressed: onTap);

  Widget _pill(IconData icon, String label, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
    decoration: BoxDecoration(color: color.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(20)),
    child: Row(mainAxisSize: MainAxisSize.min, children: [
      Icon(icon, size: 12, color: color), const SizedBox(width: 4),
      Text(label, style: _sans(size: 11, color: color)),
    ]),
  );

  Widget _statCard(String title, String value, IconData icon, Color accent) =>
      Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: _card, borderRadius: BorderRadius.circular(16),
          border: Border.all(color: accent.withValues(alpha: 0.2), width: 1),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: accent, size: 18), const SizedBox(height: 8),
          Text(title, style: _sans(size: 11, color: Colors.white38)),
          const SizedBox(height: 2),
          Text(value, style: _mono(size: 14, weight: FontWeight.w700)),
        ]),
      );

  Widget _doseCard(double dose) {
    final Color dc = dose < 5 ? _green : dose < 15 ? _yellow : dose < 30 ? _orange : _red;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: _card, borderRadius: BorderRadius.circular(16),
        border: Border.all(color: dc.withValues(alpha: 0.25), width: 1),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text("Today's Inhaled Dose", style: _sans(size: 12, color: Colors.white38)),
          Icon(Icons.air_rounded, size: 16, color: dc),
        ]),
        const SizedBox(height: 8),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          Text(dose.toStringAsFixed(2),
              style: _mono(size: 28, weight: FontWeight.w900, color: dc)),
          Padding(
            padding: const EdgeInsets.only(bottom: 4, left: 6),
            child: Text("µg inhaled today", style: _sans(size: 12, color: Colors.white38)),
          ),
        ]),
        if (condition != "Normal") ...[
          const SizedBox(height: 6),
          Text(
            condition == "Severe"
                ? "⚠️ Dose elevated: severe respiratory condition"
                : "ℹ️ Dose elevated: mild respiratory condition",
            style: _sans(size: 10, color: condition == "Severe" ? _red : _orange),
          ),
        ],
      ]),
    );
  }

  Widget _adviceCard(String advice, Color accent) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: accent.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(16),
      border: Border.all(color: accent.withValues(alpha: 0.25), width: 1),
    ),
    child: Row(children: [
      Icon(Icons.lightbulb_outline_rounded, color: accent, size: 20),
      const SizedBox(width: 12),
      Expanded(child: Text(advice, style: _sans(size: 13, color: Colors.white70, height: 1.4))),
    ]),
  );

  Widget _quickBtn(IconData icon, String label, Color color, VoidCallback onTap) =>
      GestureDetector(
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 14),
          decoration: BoxDecoration(
            color: color.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withValues(alpha: 0.3), width: 1),
          ),
          child: Column(children: [
            Icon(icon, color: color, size: 22), const SizedBox(height: 6),
            Text(label, style: _sans(size: 11, weight: FontWeight.w600, color: color)),
          ]),
        ),
      );
}

// ═══════════════════════════════════════════════════════════════════════════════
// AREA CHECKER SCREEN — now powered by IQAir
// ═══════════════════════════════════════════════════════════════════════════════
class AreaCheckerScreen extends StatefulWidget {
  const AreaCheckerScreen({super.key});
  @override
  State<AreaCheckerScreen> createState() => _AreaCheckerScreenState();
}

class _AreaCheckerScreenState extends State<AreaCheckerScreen> {
  final _searchC = TextEditingController();
  bool  _loading = false;
  Map<String, dynamic>? _result;
  String? _error;

  Future<void> _search() async {
    final query = _searchC.text.trim();
    if (query.isEmpty) return;
    setState(() { _loading = true; _result = null; _error = null; });

    final data = await iqairSearchByKeyword(query);

    setState(() {
      _loading = false;
      if (data != null) {
        _result = data;
      } else {
        _error = "No IQAir data found for \"$query\".\n"
            "Try entering a larger nearby city or check the spelling.";
      }
    });
  }

  Color  _aqiColor(double v) {
    if (v <= 50)  return _green; if (v <= 100) return _yellow;
    if (v <= 150) return _orange; if (v <= 200) return _red;
    if (v <= 300) return _purple; return _red;
  }
  String _aqiLabel(double v) {
    if (v <= 50)  return "Good"; if (v <= 100) return "Moderate";
    if (v <= 150) return "Sensitive Groups"; if (v <= 200) return "Unhealthy";
    if (v <= 300) return "Very Unhealthy"; return "Hazardous";
  }

  @override
  void dispose() { _searchC.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text("Area AQI Checker", style: _mono(size: 15)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.sensors, size: 12, color: _cyan),
              const SizedBox(width: 4),
              Text("IQAir", style: _sans(size: 10, color: _cyan)),
            ]),
          ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // ── Search bar ────────────────────────────────────────────────────
          Container(
            decoration: BoxDecoration(
              color: _card, borderRadius: BorderRadius.circular(14),
              border: Border.all(color: _cyan.withValues(alpha: 0.3), width: 1),
            ),
            child: Row(children: [
              Expanded(child: TextField(
                controller: _searchC,
                style: _sans(size: 15),
                onSubmitted: (_) => _search(),
                decoration: InputDecoration(
                  hintText: "Enter city or area (e.g. Delhi, Tokyo, Lagos)",
                  hintStyle: _sans(size: 13, color: Colors.white30),
                  prefixIcon: const Icon(Icons.search_rounded, color: _cyan, size: 20),
                  border: InputBorder.none,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 14),
                ),
              )),
              GestureDetector(
                onTap: _search,
                child: Container(
                  margin: const EdgeInsets.only(right: 6),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: BoxDecoration(color: _cyan, borderRadius: BorderRadius.circular(10)),
                  child: Text("Search",
                      style: _sans(size: 13, weight: FontWeight.w700, color: Colors.black)),
                ),
              ),
            ]),
          ),
          const SizedBox(height: 12),

          if (_loading)
            const Expanded(child: Center(child: CircularProgressIndicator(color: _cyan)))
          else if (_error != null)
            Expanded(child: Center(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              const Icon(Icons.cloud_off_rounded, color: Colors.white24, size: 48),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center,
                  style: _sans(size: 13, color: Colors.white38)),
            ])))
          else if (_result != null)
            Expanded(child: _buildResult(_result!))
          else
            Expanded(child: Center(child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              const Icon(Icons.location_city_rounded, color: Colors.white12, size: 56),
              const SizedBox(height: 16),
              Text("Search any city to see\nlive AQI data",
                  textAlign: TextAlign.center,
                  style: _sans(size: 14, color: Colors.white24)),
              const SizedBox(height: 8),
              Text("Powered by IQAir — broader global coverage",
                  style: _sans(size: 11, color: Colors.white38)),
            ]))),
        ]),
      ),
    );
  }

  Widget _buildResult(Map<String, dynamic> data) {
    final aqi    = (data['aqi']  as num).toDouble();
    final pm25   = (data['pm25'] as num).toDouble();
    final city   = data['city']    ?? '';
    final state  = data['state']   ?? '';
    final country= data['country'] ?? '';
    final color  = _aqiColor(aqi);
    final label  = _aqiLabel(aqi);
    final temp   = data['temp']    as double?;
    final humid  = data['humidity'] as double?;

    return SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Container(
        width: double.infinity, padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: _card, borderRadius: BorderRadius.circular(20),
          border: Border.all(color: color.withValues(alpha: 0.4), width: 1.5),
          boxShadow: [BoxShadow(color: color.withValues(alpha: 0.15), blurRadius: 20, spreadRadius: 2)],
        ),
        child: Column(children: [
          Row(children: [
            const Icon(Icons.location_on_rounded, color: _cyan, size: 16),
            const SizedBox(width: 6),
            Expanded(child: Text(
              [city, state, country].where((s) => s.isNotEmpty).join(", "),
              style: _sans(size: 14, weight: FontWeight.w600, color: Colors.white70),
            )),
          ]),
          const SizedBox(height: 20),
          Text(aqi.toStringAsFixed(0),
              style: _mono(size: 72, weight: FontWeight.w900, color: color)),
          Text("AQI (US)", style: _sans(size: 12, color: Colors.white38, letterSpacing: 4)),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(20),
            ),
            child: Text(label, style: _sans(size: 13, weight: FontWeight.w700, color: color)),
          ),
        ]),
      ),
      const SizedBox(height: 16),
      Text("Pollutants & Weather",
          style: _sans(size: 12, color: Colors.white38, weight: FontWeight.w600, letterSpacing: 1)),
      const SizedBox(height: 8),
      GridView.count(
        shrinkWrap: true, physics: const NeverScrollableScrollPhysics(),
        crossAxisCount: 2, childAspectRatio: 2.4, crossAxisSpacing: 10, mainAxisSpacing: 10,
        children: [
          _pollCard("PM2.5", "${pm25.toStringAsFixed(1)} µg/m³", _yellow),
          _pollCard("AQI (US)", aqi.toStringAsFixed(0), color),
          if (temp != null)   _pollCard("Temperature", "${temp.toStringAsFixed(1)} °C", _cyan),
          if (humid != null)  _pollCard("Humidity",    "${humid.toStringAsFixed(0)} %",  _purple),
        ],
      ),
      const SizedBox(height: 16),
      GestureDetector(
        onTap: () => Navigator.push(context, MaterialPageRoute(
            builder: (_) => ExposureCalculatorScreen(preloadAqi: aqi, preloadCity: city))),
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: _purple.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(14),
            border: Border.all(color: _purple.withValues(alpha: 0.3), width: 1),
          ),
          child: Row(children: [
            const Icon(Icons.calculate_outlined, color: _purple, size: 20),
            const SizedBox(width: 12),
            Expanded(child: Text("Calculate exposure for this area →",
                style: _sans(size: 13, weight: FontWeight.w600, color: _purple))),
          ]),
        ),
      ),
      const SizedBox(height: 8),
      Row(mainAxisAlignment: MainAxisAlignment.end, children: [
        const Icon(Icons.sensors, size: 10, color: Colors.white24),
        const SizedBox(width: 4),
        Text("Data via IQAir", style: _sans(size: 10, color: Colors.white24)),
      ]),
      const SizedBox(height: 24),
    ]));
  }

  Widget _pollCard(String name, String value, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
    decoration: BoxDecoration(
      color: _card, borderRadius: BorderRadius.circular(12),
      border: Border.all(color: color.withValues(alpha: 0.2), width: 1),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisAlignment: MainAxisAlignment.center, children: [
      Text(name, style: _sans(size: 11, color: Colors.white38)), const SizedBox(height: 2),
      Text(value, style: _mono(size: 13, weight: FontWeight.w700, color: color)),
    ]),
  );
}

// ═══════════════════════════════════════════════════════════════════════════════
// EXPOSURE CALCULATOR SCREEN — now powered by IQAir for city search
// ══════════════════════a═════════════════════════════════════════════════════════
class ExposureCalculatorScreen extends StatefulWidget {
  final double? preloadAqi;
  final String? preloadCity;
  const ExposureCalculatorScreen({super.key, this.preloadAqi, this.preloadCity});
  @override
  State<ExposureCalculatorScreen> createState() => _ExposureCalculatorScreenState();
}

class _ExposureCalculatorScreenState extends State<ExposureCalculatorScreen> {
  final _cityC    = TextEditingController();
  final _minutesC = TextEditingController(text: "60");
  String  _activity  = "Walking";
  bool    _loading   = false;
  String? _error;
  double? _resultAqi, _resultPm25, _resultDose;
  String? _resultCity;

  String _condition = "Normal";
  int    _age       = 25;

  @override
  void initState() {
    super.initState();
    _loadProfile().then((_) {
      if (widget.preloadAqi != null) {
        _resultAqi  = widget.preloadAqi;
        _resultPm25 = aqiToPm25(widget.preloadAqi!);
        _resultCity = widget.preloadCity;
        _cityC.text = widget.preloadCity ?? "";
        _calculate(skipFetch: true);
      }
    });
  }

  Future<void> _loadProfile() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    setState(() {
      _condition = p.getString("condition") ?? "Normal";
      _age       = p.getInt("age")          ?? 25;
    });
  }

  Future<void> _calculate({bool skipFetch = false}) async {
    final minutes = double.tryParse(_minutesC.text.trim());
    if (minutes == null || minutes <= 0) {
      setState(() => _error = "Please enter valid duration in minutes.");
      return;
    }
    setState(() { _loading = !skipFetch; _error = null; });

    double aqi; String city;
    if (skipFetch && _resultAqi != null) {
      aqi  = _resultAqi!;
      city = _resultCity ?? "";
    } else {
      final query = _cityC.text.trim();
      if (query.isEmpty) {
        setState(() { _loading = false; _error = "Please enter a city or area."; });
        return;
      }

      // ── Use IQAir for city search ─────────────────────────────────────────
      final data = await iqairSearchByKeyword(query);
      if (data == null) {
        setState(() {
          _loading = false;
          _error = "No IQAir data found for \"$query\".\nTry a larger nearby city.";
        });
        return;
      }
      aqi  = (data['aqi'] as num).toDouble();
      city = [data['city'], data['state'], data['country']]
          .where((s) => s != null && s.isNotEmpty).join(", ");
    }

    final pm25 = aqiToPm25(aqi);
    final vr   = getEffectiveVentilationRate(_activity, _condition, _age);
    final dep  = getDepositionFactor(_condition);
    final dose = pm25 * vr * dep * minutes;

    setState(() {
      _loading     = false;
      _resultAqi   = aqi;
      _resultPm25  = pm25;
      _resultDose  = dose;
      _resultCity  = city;
    });
  }

  Color _aqiColor(double v) {
    if (v <= 50)  return _green; if (v <= 100) return _yellow;
    if (v <= 150) return _orange; if (v <= 200) return _red;
    if (v <= 300) return _purple; return _red;
  }

  @override
  void dispose() { _cityC.dispose(); _minutesC.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text("Exposure Calculator", style: _mono(size: 15)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.sensors, size: 12, color: _cyan),
              const SizedBox(width: 4),
              Text("IQAir", style: _sans(size: 10, color: _cyan)),
            ]),
          ),
        ],
      ),
      body: ListView(padding: const EdgeInsets.all(16), children: [
        Text("Estimate your PM2.5 dose for any area",
            style: _sans(size: 13, color: Colors.white38)),

        if (_condition != "Normal") ...[
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: (_condition == "Severe" ? _red : _orange).withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                  color: (_condition == "Severe" ? _red : _orange).withValues(alpha: 0.3)),
            ),
            child: Row(children: [
              Icon(Icons.medical_services_outlined, size: 13,
                  color: _condition == "Severe" ? _red : _orange),
              const SizedBox(width: 8),
              Expanded(child: Text(
                "Profile: $_condition condition, age $_age — dose factors adjusted",
                style: _sans(size: 11, color: _condition == "Severe" ? _red : _orange),
              )),
            ]),
          ),
        ],

        const SizedBox(height: 16),
        _inputBox(
          label: "City / Area", controller: _cityC,
          hint: "e.g. Mumbai, London, Lagos, São Paulo",
          icon: Icons.location_city_rounded,
        ),
        const SizedBox(height: 12),
        _inputBox(
          label: "Duration (minutes)", controller: _minutesC,
          hint: "e.g. 60", icon: Icons.timer_outlined, numeric: true,
        ),
        const SizedBox(height: 16),
        Text("Activity Level", style: _sans(size: 12, color: Colors.white38)),
        const SizedBox(height: 8),
        Row(children: ["Resting", "Walking", "Running"].map((e) {
          final sel   = e == _activity;
          final color = e == "Running" ? _red : e == "Walking" ? _yellow : _green;
          return Expanded(child: Padding(
            padding: const EdgeInsets.only(right: 8),
            child: GestureDetector(
              onTap: () => setState(() => _activity = e),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                padding: const EdgeInsets.symmetric(vertical: 12),
                decoration: BoxDecoration(
                  color: sel ? color.withValues(alpha: 0.18) : _card,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: sel ? color : Colors.white12, width: 1.5),
                ),
                child: Center(child: Text(e,
                    style: _sans(size: 12, weight: FontWeight.w600,
                        color: sel ? color : Colors.white38))),
              ),
            ),
          ));
        }).toList()),
        const SizedBox(height: 20),
        SizedBox(
          height: 50,
          child: ElevatedButton(
            onPressed: _loading ? null : () => _calculate(),
            style: ElevatedButton.styleFrom(
              backgroundColor: _purple, foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            child: _loading
                ? const SizedBox(width: 20, height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                : Text("Calculate Exposure",
                    style: _sans(size: 15, weight: FontWeight.w700, color: Colors.white)),
          ),
        ),
        if (_error != null) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: _red.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(10),
              border: Border.all(color: _red.withValues(alpha: 0.3)),
            ),
            child: Text(_error!, style: _sans(size: 12, color: _red)),
          ),
        ],
        if (_resultDose != null) ...[const SizedBox(height: 24), _buildResults()],
      ]),
    );
  }

  Widget _buildResults() {
    final aqi     = _resultAqi!;
    final pm25    = _resultPm25!;
    final dose    = _resultDose!;
    final city    = _resultCity ?? "";
    final color   = _aqiColor(aqi);
    final minutes = double.tryParse(_minutesC.text.trim()) ?? 0;
    final vr      = getEffectiveVentilationRate(_activity, _condition, _age);
    final dep     = getDepositionFactor(_condition);

    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text("Results", style: _mono(size: 13, weight: FontWeight.w700, color: _cyan)),
      const SizedBox(height: 10),
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: _card, borderRadius: BorderRadius.circular(16),
          border: Border.all(color: color.withValues(alpha: 0.3), width: 1),
        ),
        child: Row(children: [
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(city, style: _sans(size: 13, weight: FontWeight.w600, color: Colors.white60)),
            const SizedBox(height: 4),
            Text("AQI ${aqi.toStringAsFixed(0)}  ·  PM2.5 ${pm25.toStringAsFixed(1)} µg/m³",
                style: _mono(size: 13, weight: FontWeight.w700, color: color)),
          ])),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: color.withValues(alpha: 0.18), borderRadius: BorderRadius.circular(12),
            ),
            child: Text(aqi.toStringAsFixed(0),
                style: _mono(size: 24, weight: FontWeight.w900, color: color)),
          ),
        ]),
      ),
      const SizedBox(height: 10),
      Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: _card, borderRadius: BorderRadius.circular(16),
          border: Border.all(color: color.withValues(alpha: 0.3), width: 1),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text("Estimated Dose", style: _sans(size: 12, color: Colors.white38)),
          const SizedBox(height: 8),
          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(dose.toStringAsFixed(1),
                style: _mono(size: 32, weight: FontWeight.w900)),
            Padding(
              padding: const EdgeInsets.only(bottom: 4, left: 6),
              child: Text("µg inhaled", style: _sans(size: 12, color: Colors.white38)),
            ),
          ]),
          const SizedBox(height: 4),
          Text("Over ${minutes.toStringAsFixed(0)} min of $_activity in $city",
              style: _sans(size: 11, color: Colors.white38)),
          const SizedBox(height: 8),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.04),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text("Applied factors", style: _sans(size: 10, color: Colors.white38)),
              const SizedBox(height: 4),
              Text(
                "Ventilation: ${vr.toStringAsFixed(4)} m³/min  ·  Deposition: ${dep.toStringAsFixed(2)}"
                "\nCondition: $_condition  ·  Age: $_age yrs  ·  Source: IQAir",
                style: _mono(size: 10, color: Colors.white30),
              ),
            ]),
          ),
        ]),
      ),
    ]);
  }

  Widget _inputBox({
    required String label,
    required TextEditingController controller,
    required String hint,
    required IconData icon,
    bool numeric = false,
  }) =>
      Container(
        decoration: BoxDecoration(
          color: _card, borderRadius: BorderRadius.circular(12),
          border: Border.all(color: Colors.white12),
        ),
        child: TextField(
          controller: controller,
          keyboardType: numeric ? TextInputType.number : TextInputType.text,
          style: _sans(size: 15),
          decoration: InputDecoration(
            labelText: label,
            labelStyle: _sans(size: 12, color: Colors.white38),
            hintText: hint,
            hintStyle: _sans(size: 13, color: Colors.white24),
            prefixIcon: Icon(icon, size: 18, color: _cyan),
            border: InputBorder.none,
            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          ),
        ),
      );
}

// ═══════════════════════════════════════════════════════════════════════════════
// PROFILE SCREEN — unchanged
// ═══════════════════════════════════════════════════════════════════════════════
class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});
  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  final _ageC    = TextEditingController();
  final _heightC = TextEditingController();
  final _weightC = TextEditingController();
  String _condition = "Normal";
  bool   _saving    = false;

  @override
  void initState() { super.initState(); _load(); }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    _ageC.text    = (p.getInt("age")        ?? 20).toString();
    _heightC.text = (p.getDouble("height")  ?? 170.0).toString();
    _weightC.text = (p.getDouble("weight")  ?? 70.0).toString();
    setState(() => _condition = p.getString("condition") ?? "Normal");
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      final p = await SharedPreferences.getInstance();
      await p.setInt("age",        int.parse(_ageC.text));
      await p.setDouble("height",  double.parse(_heightC.text));
      await p.setDouble("weight",  double.parse(_weightC.text));
      await p.setString("condition", _condition);
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Invalid input — please check fields")),
      );
    }
    if (mounted) setState(() => _saving = false);
  }

  @override
  void dispose() { _ageC.dispose(); _heightC.dispose(); _weightC.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text("Profile", style: _mono(size: 16))),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        _field("Age (years)",   _ageC,    Icons.cake_outlined),
        const SizedBox(height: 16),
        _field("Height (cm)",   _heightC, Icons.height_rounded),
        const SizedBox(height: 16),
        _field("Weight (kg)",   _weightC, Icons.monitor_weight_outlined),
        const SizedBox(height: 20),
        Text("Respiratory Health Condition", style: _sans(size: 12, color: Colors.white38)),
        const SizedBox(height: 6),
        Text(
          "This affects how much PM2.5 your airways retain. "
          "Inflamed or narrowed airways (asthma, COPD, rhinitis) increase exposure dose.",
          style: _sans(size: 11, color: Colors.white30, height: 1.5),
        ),
        const SizedBox(height: 12),
        Row(children: ["Normal", "Mild", "Severe"].map((e) {
          final sel   = e == _condition;
          final color = e == "Severe" ? _red : e == "Mild" ? _orange : _green;
          return Expanded(child: Padding(
            padding: const EdgeInsets.only(right: 8),
            child: GestureDetector(
              onTap: () => setState(() => _condition = e),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                padding: const EdgeInsets.symmetric(vertical: 12),
                decoration: BoxDecoration(
                  color: sel ? color.withValues(alpha: 0.18) : _card,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: sel ? color : Colors.white12, width: 1.5),
                ),
                child: Center(child: Text(e,
                    style: _sans(size: 13, weight: FontWeight.w600,
                        color: sel ? color : Colors.white54))),
              ),
            ),
          ));
        }).toList()),
        const SizedBox(height: 12),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.04),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white10),
          ),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text("Dose factors for your profile",
                style: _sans(size: 11, color: Colors.white38)),
            const SizedBox(height: 8),
            _factorRow("Deposition factor",
                "${getDepositionFactor(_condition).toStringAsFixed(2)} "
                "(${_condition == "Normal" ? "EPA standard" : _condition == "Mild" ? "+25% — inflamed airways" : "+50% — severely impaired clearance"})"),
            const SizedBox(height: 4),
            _factorRow("Ventilation (Resting)",
                "${getEffectiveVentilationRate("Resting", _condition, int.tryParse(_ageC.text) ?? 25).toStringAsFixed(4)} m³/min"),
            const SizedBox(height: 4),
            _factorRow("Ventilation (Walking)",
                "${getEffectiveVentilationRate("Walking", _condition, int.tryParse(_ageC.text) ?? 25).toStringAsFixed(4)} m³/min"),
            const SizedBox(height: 4),
            _factorRow("Ventilation (Running)",
                "${getEffectiveVentilationRate("Running", _condition, int.tryParse(_ageC.text) ?? 25).toStringAsFixed(4)} m³/min"),
          ]),
        ),
        const SizedBox(height: 32),
        SizedBox(height: 52, child: ElevatedButton(
          onPressed: _saving ? null : _save,
          style: ElevatedButton.styleFrom(
            backgroundColor: _cyan, foregroundColor: Colors.black,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
          ),
          child: _saving
              ? const SizedBox(width: 20, height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2, color: Colors.black))
              : Text("Save Profile",
                  style: _sans(size: 15, weight: FontWeight.w700, color: Colors.black)),
        )),
      ]),
    );
  }

  Widget _factorRow(String label, String value) => Row(children: [
    Expanded(child: Text(label, style: _sans(size: 10, color: Colors.white38))),
    Text(value, style: _mono(size: 10, color: Colors.white60)),
  ]);

  Widget _field(String label, TextEditingController c, IconData icon) => Container(
    decoration: BoxDecoration(
      color: _card, borderRadius: BorderRadius.circular(12),
      border: Border.all(color: Colors.white12),
    ),
    child: TextField(
      controller: c,
      keyboardType: TextInputType.number,
      style: _sans(size: 15),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: _sans(size: 12, color: Colors.white38),
        prefixIcon: Icon(icon, size: 18, color: _cyan),
        border: InputBorder.none,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      ),
    ),
  );
}

// ═══════════════════════════════════════════════════════════════════════════════
// HISTORY SCREEN — unchanged
// ═══════════════════════════════════════════════════════════════════════════════
class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});
  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  Map<String, dynamic> _history = {};
  double _todayDose = 0;
  bool   _loading   = true;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _load();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) => _load());
  }

  @override
  void dispose() { _timer?.cancel(); super.dispose(); }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    await p.reload();
    final today    = _dateKey(DateTime.now());
    final lastDate = p.getString("last_date") ?? "";
    final raw      = p.getString("history");
    final Map<String, dynamic> history =
        raw != null ? Map<String, dynamic>.from(jsonDecode(raw)) : {};

    if (lastDate != today) {
      if (lastDate.isNotEmpty) {
        history[lastDate] = p.getDouble("dose") ?? 0.0;
        await p.setString("history", jsonEncode(history));
      }
      await p.setDouble("dose", 0);
      await p.setString("last_date", today);
    }

    final todayDose = (lastDate == today) ? (p.getDouble("dose") ?? 0.0) : 0.0;
    history.remove(today);

    if (!mounted) return;
    setState(() {
      _todayDose = todayDose;
      _history   = history;
      _loading   = false;
    });
  }

  Color _doseColor(double d) {
    if (d < 5)  return _green;
    if (d < 15) return _yellow;
    if (d < 30) return _orange;
    return _red;
  }

  @override
  Widget build(BuildContext context) {
    final today      = _dateKey(DateTime.now());
    final todayColor = _doseColor(_todayDose);
    final sorted     = _history.entries.toList()
      ..sort((a, b) => b.key.compareTo(a.key));

    return Scaffold(
      appBar: AppBar(title: Text("Exposure History", style: _mono(size: 15))),
      body: _loading
          ? const Center(child: CircularProgressIndicator(color: _cyan))
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Container(
                  width: double.infinity, padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: _card, borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: todayColor, width: 2),
                    boxShadow: [BoxShadow(
                      color: todayColor.withValues(alpha: 0.25),
                      blurRadius: 24, spreadRadius: 4,
                    )],
                  ),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      Icon(Icons.today_rounded, color: todayColor, size: 16),
                      const SizedBox(width: 6),
                      Text("Today  ·  $today",
                          style: _sans(size: 12, color: Colors.white38)),
                    ]),
                    const SizedBox(height: 12),
                    Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                      Text(_todayDose.toStringAsFixed(2),
                          style: _mono(size: 48, weight: FontWeight.w900, color: todayColor)),
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8, left: 8),
                        child: Text("µg inhaled", style: _sans(size: 13, color: Colors.white38)),
                      ),
                    ]),
                    const SizedBox(height: 6),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                      decoration: BoxDecoration(
                        color: todayColor.withValues(alpha: 0.15),
                        borderRadius: BorderRadius.circular(20),
                      ),
                      child: Text(
                        _todayDose < 5  ? "Low Exposure"      :
                        _todayDose < 15 ? "Moderate Exposure" :
                        _todayDose < 30 ? "High Exposure"     : "Very High Exposure",
                        style: _sans(size: 12, weight: FontWeight.w600, color: todayColor),
                      ),
                    ),
                  ]),
                ),
                const SizedBox(height: 20),
                if (sorted.isNotEmpty) ...[
                  Text("Previous Days",
                      style: _sans(size: 12, color: Colors.white38,
                          weight: FontWeight.w600, letterSpacing: 1)),
                  const SizedBox(height: 10),
                  ...sorted.map((e) {
                    final dose  = (e.value as num).toDouble();
                    final color = _doseColor(dose);
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Container(
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: _card, borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: color.withValues(alpha: 0.2), width: 1),
                        ),
                        child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                          Text(e.key,
                              style: _sans(size: 13, weight: FontWeight.w600,
                                  color: Colors.white70)),
                          Text("${dose.toStringAsFixed(2)} µg",
                              style: _mono(size: 13, weight: FontWeight.w700, color: color)),
                        ]),
                      ),
                    );
                  }),
                ] else
                  Center(child: Padding(
                    padding: const EdgeInsets.only(top: 20),
                    child: Text("No previous data yet",
                        style: _sans(size: 13, color: Colors.white38)),
                  )),
              ],
            ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════════
// ABOUT SCREEN — updated to reflect dual API usage
// ═══════════════════════════════════════════════════════════════════════════════
class AboutScreen extends StatelessWidget {
  const AboutScreen({super.key});
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text("About AirDose", style: _mono(size: 15))),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        _section("How It Works",
          "AirDose tracks your real-time PM2.5 exposure by combining live AQI data "
          "with your body's ventilation rate, adjusted for activity level, age, and "
          "respiratory health condition."),
        const SizedBox(height: 16),
        _section("Data Sources",
          "Home screen GPS tracking → WAQI (World Air Quality Index)\n"
          "Updates every 60 seconds using your GPS location.\n\n"
          "Area Checker & Exposure Calculator → IQAir (AirVisual)\n"
          "Broader global city coverage via geocoding + nearest station lookup. "
          "IQAir covers 100+ countries with real-time US AQI (PM2.5-based)."),
        const SizedBox(height: 16),
        _section("Dose Formula",
          "Dose (µg) = PM2.5 × Effective Ventilation Rate × Deposition Factor × Time\n\n"
          "Base ventilation rates (m³/min):\n"
          "  Resting = 0.007 · Walking = 0.02 · Running = 0.06\n\n"
          "Age modifiers:\n"
          "  Children (<12 yrs) ×1.35\n"
          "  Elderly (>65 yrs)  ×1.15\n"
          "  Adults             ×1.00\n\n"
          "Respiratory condition modifiers:\n"
          "  Normal → Ventilation ×1.00 · Deposition 0.40 (EPA standard)\n"
          "  Mild   → Ventilation ×1.30 · Deposition 0.50 (inflamed airways)\n"
          "  Severe → Ventilation ×1.65 · Deposition 0.60 (impaired clearance)\n\n"
          "PM2.5 is derived from AQI using the official EPA piecewise linear formula."),
        const SizedBox(height: 16),
        _section("Notifications",
          "AirDose sends one alert per day when AQI exceeds 100.\n\n"
          "• AQI 101–150 → Unhealthy for sensitive groups\n"
          "• AQI 151–200 → Unhealthy for all\n"
          "• AQI 201–300 → Very Unhealthy\n"
          "• AQI 300+   → Hazardous"),
        const SizedBox(height: 16),
        _section("Area Checker & Exposure Calculator",
          "Search any city worldwide using IQAir's global database. "
          "The search geocodes your query to coordinates, then finds the nearest "
          "IQAir monitoring station automatically.\n\n"
          "The Exposure Calculator estimates PM2.5 inhaled for any city and duration, "
          "using your saved profile (age + condition) for accurate dose factors."),
      ]),
    );
  }

  Widget _section(String title, String body) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(
      color: _card, borderRadius: BorderRadius.circular(14),
      border: Border.all(color: _cyan.withValues(alpha: 0.15), width: 1),
    ),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(title, style: _mono(size: 13, weight: FontWeight.w700, color: _cyan)),
      const SizedBox(height: 8),
      Text(body, style: _sans(size: 13, color: Colors.white60, height: 1.6)),
    ]),
  );
}
