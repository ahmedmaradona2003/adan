import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:adhan/adhan.dart';
import 'package:intl/intl.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:audioplayers/audioplayers.dart';

/// --------------------------------------------------
/// ضع هنا مفتاح OpenWeather َ
/// --------------------------------------------------
const String openWeatherApiKey = "797cfe5be208223c8917894e495b2c15";

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await initializeDateFormatting('ar', null);
  runApp(const PrayerApp());
}

class PrayerApp extends StatelessWidget {
  const PrayerApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Prayer Times',
      debugShowCheckedModeBanner: false,
      home: const PrayerHome(),
    );
  }
}

class PrayerHome extends StatefulWidget {
  const PrayerHome({super.key});

  @override
  State<PrayerHome> createState() => _PrayerHomeState();
}

class _PrayerHomeState extends State<PrayerHome> {
  Position? _position;
  double? _elevation; // from GPS (position.altitude) OR fallback via open-elevation if you add
  double? _temperature;
  _PrayerTimesWrapper? _times;
  final AudioPlayer _audioPlayer = AudioPlayer();
  bool _loading = true;
  String? _error;
  Timer? _prayerTimer; // المؤقت لتشغيل الأذان

  // default calculation method + madhab (Shafi)
  late CalculationParameters _calcParams;

  @override
  void initState() {
    super.initState();
    // إصلاح الخطأ: يجب استخدام getParameters() بعد اختيار الطريقة
    _calcParams = CalculationMethod.muslim_world_league.getParameters();
    _calcParams.madhab = Madhab.shafi;
    _initAll();
  }

  @override
  void dispose() {
    _prayerTimer?.cancel(); // إلغاء المؤقت عند إغلاق التطبيق
    _audioPlayer.dispose();
    super.dispose();
  }

  Future<void> _initAll() async {
    setState(() { _loading = true; _error = null; });
    try {
      await _getLocation();
      if (_position != null) {
        // use GPS altitude if available
        _elevation = _position!.altitude;
        await Future.wait([_getWeather()]);
        _calculatePrayerTimes();
        _startPrayerTimer(); // بدء المؤقت بعد حساب الأوقات
      } else {
        _error = "تعذر الحصول على الموقع.";
      }
    } catch (e) {
      _error = e.toString();
    } finally {
      setState(() { _loading = false; });
    }
  }

  // ---------------------- Location ----------------------
  Future<void> _getLocation() async {
    try {
      // Desktop fallback (Windows / Mac / Linux) — ثابت للتجريب
      if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) {
        _position = Position(
          latitude: 30.0444,
          longitude: 31.2357,
          timestamp: DateTime.now(),
          accuracy: 0.0,
          altitude: 0.0,
          altitudeAccuracy: 0.0,
          heading: 0.0,
          headingAccuracy: 0.0,
          speed: 0.0,
          speedAccuracy: 0.0,
        );
        return;
      }

      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        _error = "خدمات الموقع غير مفعلّة.";
        return;
      }

      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.deniedForever) {
        _error = "صلاحيات الموقع مرفوضة نهائياً.";
        return;
      }
      _position = await Geolocator.getCurrentPosition(desiredAccuracy: LocationAccuracy.best);
    } catch (e) {
      _error = "خطأ في الحصول على الموقع: $e";
    }
  }

  // ---------------------- Weather (OpenWeather) ----------------------
  Future<void> _getWeather() async {
    if (_position == null) return;
    if (openWeatherApiKey.isEmpty) return;
    try {
      final lat = _position!.latitude;
      final lon = _position!.longitude;
      final url = Uri.parse(
          "https://api.openweathermap.org/data/2.5/weather?lat=$lat&lon=$lon&units=metric&appid=$openWeatherApiKey"
      );
      final res = await http.get(url).timeout(const Duration(seconds: 10));
      if (res.statusCode == 200) {
        final js = jsonDecode(res.body);
        final t = js['main']?['temp'];
        if (t != null) _temperature = (t as num).toDouble();
      } else {
        _error = "فشل جلب الطقس: ${res.statusCode}";
      }
    } catch (e) {
      _error = "خطأ جلب الطقس: $e";
    }
  }

  // ---------------------- Prayer times calculation ----------------------
  void _calculatePrayerTimes() {
    if (_position == null) return;
    final coords = Coordinates(_position!.latitude, _position!.longitude);
    final date = DateComponents.from(DateTime.now());

    // create PrayerTimes
    final baseTimes = PrayerTimes(coords, date, _calcParams);

    // apply elevation correction approximation (minutes) if altitude available
    DateTime adjust(DateTime t, double minutesDelta) {
      final int minutes = minutesDelta.round();
      return t.add(Duration(minutes: minutes));
    }

    double corr = 0.0;
    if (_elevation != null && _elevation! > 0) {
      // small correction formula (approx): difference in minutes ~ k * sqrt(altitude)
      // we use a gentle factor to avoid big jumps; tweak k as needed
      corr = 0.03 * sqrt(_elevation!); // yields small minutes correction
    }

    // create adjusted times map
    final Map<String, DateTime> map = {
      'fajr': baseTimes.fajr,
      'sunrise': baseTimes.sunrise,
      'dhuhr': baseTimes.dhuhr,
      'asr': baseTimes.asr,
      'maghrib': baseTimes.maghrib,
      'isha': baseTimes.isha,
    };

    // apply correction: advance fajr/sunrise earlier, delay maghrib/isha later
    if (corr != 0.0) {
      map['fajr'] = adjust(map['fajr']!, -corr);
      map['sunrise'] = adjust(map['sunrise']!, -corr);
      map['maghrib'] = adjust(map['maghrib']!, corr);
      map['isha'] = adjust(map['isha']!, corr);
    }

    // wrap into PrayerTimes-like object: easier is to store times in a small wrapper
    _times = _PrayerTimesWrapper(map);
  }

  // ---------------------- Prayer Timer ----------------------
  void _startPrayerTimer() {
    _prayerTimer?.cancel(); // إلغاء أي مؤقت سابق

    if (_times == null || _position == null) return;

    final now = DateTime.now();
    DateTime? nextPrayerTime;
    String? nextPrayerName;

    // قائمة أوقات الصلاة بالترتيب
    final prayerTimes = {
      'الفجر': _times!.fajr,
      'الشروق': _times!.sunrise,
      'الظهر': _times!.dhuhr,
      'العصر': _times!.asr,
      'المغرب': _times!.maghrib,
      'العشاء': _times!.isha,
    };

    // البحث عن وقت الصلاة التالي
    for (final entry in prayerTimes.entries) {
      if (entry.value.isAfter(now)) {
        nextPrayerTime = entry.value;
        nextPrayerName = entry.key;
        break;
      }
    }

    // إذا لم يكن هناك صلاة متبقية اليوم، فستكون صلاة الفجر لليوم التالي
    if (nextPrayerTime == null) {
      final tomorrow = DateComponents.from(now.add(const Duration(days: 1)));
      final coords = Coordinates(_position!.latitude, _position!.longitude);
      final tomorrowTimes = PrayerTimes(coords, tomorrow, _calcParams);
      nextPrayerTime = tomorrowTimes.fajr;
      nextPrayerName = 'الفجر (غداً)';
    }

    final durationUntilNextPrayer = nextPrayerTime.difference(now);

    // إذا كانت المدة معقولة (أكثر من ثانية واحدة)
    if (durationUntilNextPrayer.inSeconds > 1) {
      print('الصلاة التالية: $nextPrayerName في $nextPrayerTime');
      _prayerTimer = Timer(durationUntilNextPrayer, () {
        _playAdhan(nextPrayerName!);
        // إعادة تشغيل المؤقت لحساب وقت الصلاة الذي يليه
        _initAll();
      });
    }
  }

  // ---------------------- Play adhan from assets ----------------------
  Future<void> _playAdhan(String prayerName) async {
    try {
      print('تشغيل أذان $prayerName...');
      // play assets/adhan_test.mp3 (ensure file present and pubspec lists it)
      await _audioPlayer.stop();
      await _audioPlayer.play(AssetSource('adhan_test.mp3')); // تم التعديل لاستخدام ملف الاختبار (بدون assets/ مكررة)
      print('تم إرسال أمر التشغيل بنجاح.');
    } catch (e) {
      // طباعة الخطأ الذي يمنع التشغيل
      print('خطأ في تشغيل الأذان: $e');
    }
  }

  // ---------------------- UI ----------------------
  @override
  Widget build(BuildContext context) {
    final arabicDate = DateFormat.yMMMMEEEEd('ar').format(DateTime.now());
    return Stack(
      children: [
        // 1. Background Image
        Positioned.fill(
          child: Image.asset(
            'assets/background.jpg', //  pubspec.yaml
            fit: BoxFit.cover,
          ),
        ),
        // 2. Content
        Scaffold(
          backgroundColor: Colors.transparent, //
          appBar: AppBar(
            title: const Text('مواقيت الصلاة'),
            centerTitle: true,
            backgroundColor: Colors.black.withOpacity(0.5),
            elevation: 0,
          ),
          body: _loading
              ? const Center(child: CircularProgressIndicator())
              : Padding(
            padding: const EdgeInsets.all(14.0),
            child: SingleChildScrollView(
              child: Column(
                children: [
                  Card(
                    color: Colors.white.withOpacity(0.8),
                    child: ListTile(
                      title: Text('التاريخ: $arabicDate'),
                      subtitle: Text(_position == null
                          ? 'الموقع غير متوفر'
                          : 'Lat ${_position!.latitude.toStringAsFixed(5)}, Lon ${_position!.longitude.toStringAsFixed(5)}'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Card(
                    color: Colors.white.withOpacity(0.8),
                    child: ListTile(
                      title: const Text('ارتفاع (متر)'),
                      subtitle: Text(_elevation?.toStringAsFixed(2) ?? _position?.altitude.toStringAsFixed(2) ?? 'غير متوفر'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Card(
                    color: Colors.white.withOpacity(0.8),
                    child: ListTile(
                      title: const Text('درجة الحرارة (°C)'),
                      subtitle: Text(_temperature != null ? _temperature!.toStringAsFixed(1) : 'غير متوفر'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _times == null
                      ? const Center(child: Text('تعذر حساب أوقات الصلاة.', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)))
                      : _PrayerTimesCard(timesWrapper: _times!),
                  const SizedBox(height: 20),
                  ElevatedButton.icon(
                    onPressed: _initAll,
                    icon: const Icon(Icons.refresh),
                    label: const Text('تحديث'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.blue.withOpacity(0.8),
                      foregroundColor: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 8),
                  ElevatedButton.icon(
                    onPressed: () => _playAdhan('معاينة'),
                    icon: const Icon(Icons.volume_up),
                    label: const Text('تشغيل الأذان الآن (معاينة)'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.green.withOpacity(0.8),
                      foregroundColor: Colors.white,
                    ),
                  ),
                  if (_error != null) ...[
                    const SizedBox(height: 12),
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8.0),
                      child: Text('خطأ: $_error', style: const TextStyle(color: Colors.red, backgroundColor: Colors.white70, fontWeight: FontWeight.bold)),
                    ),
                  ],
                  const SizedBox(height: 30),
                  Text('ملاحظة: يتم استخدام ارتفاع الجهاز (GPS altitude) إن توفر.', style: TextStyle(color: Colors.white70)),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

// Small wrapper to carry adjusted prayer times
class _PrayerTimesWrapper {
  final Map<String, DateTime> _map;
  _PrayerTimesWrapper(this._map);

  DateTime get fajr => _map['fajr']!;
  DateTime get sunrise => _map['sunrise']!;
  DateTime get dhuhr => _map['dhuhr']!;
  DateTime get asr => _map['asr']!;
  DateTime get maghrib => _map['maghrib']!;
  DateTime get isha => _map['isha']!;

  Map<String, DateTime> toMap() => _map;
}

class _PrayerTimesCard extends StatelessWidget {
  final _PrayerTimesWrapper timesWrapper;
  const _PrayerTimesCard({required this.timesWrapper, super.key});

  @override
  Widget build(BuildContext context) {
    final df = DateFormat('hh:mm a');
    final map = {
      'الفجر': timesWrapper.fajr,
      'الشروق': timesWrapper.sunrise,
      'الظهر': timesWrapper.dhuhr,
      'العصر': timesWrapper.asr,
      'المغرب': timesWrapper.maghrib,
      'العشاء': timesWrapper.isha,
    };

    return Card(
      elevation: 6,
      color: Colors.white.withOpacity(0.8),
      child: Padding(
        padding: const EdgeInsets.all(12.0),
        child: Column(
          children: map.entries.map((e) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(e.key, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
                  Text(e.value != null ? df.format(e.value!) : '--:--', style: const TextStyle(fontSize: 18)),
                ],
              ),
            );
          }).toList(),
        ),
      ),
    );
  }
}
